#!/usr/bin/env bash
# Liveness checker for one submitted job.
#
#   watchdog.sh <job-id> [log-tail-lines]
#
# It decides that a job has finished by finding the sentinel exit file the
# job writes when its payload ends, whatever the outcome. It never lists
# remote processes: a missing process is ambiguous, a sentinel file is not.
# A failed poll means the connection failed, nothing more, so the loop just
# retries.
#
# Run it with `gpu-ops watch JOB`, which loads the configured values and
# execs this file. It reads them from its own environment and loads nothing.
#
# Exit code: the payload's own exit code, or 2 if the deadline passed with
# no sentinel and no terminal state.

set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }

: "${SLURM_REMOTE_USER:?SLURM_REMOTE_USER is not set}"
: "${SLURM_REMOTE_HOST:?SLURM_REMOTE_HOST is not set}"

DEST="$SLURM_REMOTE_USER@$SLURM_REMOTE_HOST"
SSH_OPTS="${SLURM_SSH_OPTS:--o BatchMode=yes}"

# A login host caps concurrent sessions, and that budget is shared with
# everyone else using the same account, so the default cadence is slow on
# purpose. Sentinel files answer late just as well as early.
POLL_INTERVAL="${OPS_POLL_INTERVAL:-1800}"
# Hard ceiling on one watch, so a forgotten watchdog cannot poll forever.
MAX_WATCH_SECONDS="${OPS_MAX_WATCH_SECONDS:-172800}"
# A login host can accept the connection and then stall; a connect timeout
# does not bound that. Every remote call gets a hard alarm instead.
SSH_TIMEOUT="${OPS_SSH_TIMEOUT:-75}"

JOB_ID="${1:-}"
TAIL_LINES="${2:-15}"
[ -n "$JOB_ID" ] || die "usage: watchdog.sh <job-id> [log-tail-lines]"
# It is interpolated into commands that run on the remote host, so refuse
# anything that is not a job id.
case "$JOB_ID" in
    [!0-9]*|*[!0-9A-Za-z_.]*)
        die "a job id starts with a digit, e.g. 12345, 12345_7, 12345.batch. Got '$JOB_ID'." ;;
esac

: "${SLURM_REMOTE_ROOT:?SLURM_REMOTE_ROOT is not set}"
: "${SLURM_NAMESPACE:?SLURM_NAMESPACE is not set}"
: "${OPS_REPO_NAME:?OPS_REPO_NAME is not set; run from the consumer checkout or pass --repo}"

LOG_DIR="$SLURM_REMOTE_ROOT/$SLURM_NAMESPACE/$OPS_REPO_NAME/${OPS_LOG_DIR:-logs}"

# A function, not a string variable: a string variable is not word-split
# by every shell that might run this.
# shellcheck disable=SC2086
run_ssh() {
    perl -e 'alarm shift; exec @ARGV' "$SSH_TIMEOUT" \
        ssh $SSH_OPTS "$DEST" "$@"
}

stamp() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# One remote call per cycle. Three blocks come back in one payload: the
# sentinel, the scheduler's own state, and a log tail. Each block ends
# with `true` so the exit code reports the connection only.
poll_once() {
    run_ssh "
        echo '<<<sentinel>>>'
        cat '$LOG_DIR'/*'$JOB_ID'*.exit 2>/dev/null
        echo '<<<state>>>'
        squeue -h -j '$JOB_ID' -o '%T' 2>/dev/null \
          || sacct -n -X -j '$JOB_ID' --format=State 2>/dev/null \
          || true
        echo '<<<log>>>'
        tail -n '$TAIL_LINES' '$LOG_DIR'/*'$JOB_ID'*.out 2>/dev/null || true
        true
    "
}

section() {
    printf '%s\n' "$2" | awk -v s="<<<$1>>>" '
        $0 ~ "^" s "$" { on = 1; next }
        /^<<</ { on = 0 }
        on { print }
    '
}

echo "$(stamp) watchdog up: job=$JOB_ID interval=${POLL_INTERVAL}s"

started=$(date +%s)
fail_streak=0

while :; do
    if out=$(poll_once 2>/dev/null); then
        fail_streak=0
        sentinel=$(section sentinel "$out" | tr -d '[:space:]')
        state=$(section state "$out" | head -1 | tr -d '[:space:]')

        case "$sentinel" in
            '') ;;
            *[!0-9]*)
                echo "$(stamp) job=$JOB_ID sentinel is not a number: $sentinel"
                section log "$out"
                exit 2
                ;;
            *)
                echo "$(stamp) job=$JOB_ID finished rc=$sentinel state=${state:-unknown}"
                section log "$out"
                exit "$sentinel"
                ;;
        esac

        case "$state" in
            # COMPLETING is terminal enough to stop waiting on the queue,
            # but the sentinel is the authority, so keep polling for it.
            COMPLETED|FAILED|CANCELLED*|TIMEOUT|OUT_OF_MEMORY|NODE_FAIL|PREEMPTED|BOOT_FAIL)
                echo "$(stamp) job=$JOB_ID scheduler state=$state, no sentinel yet"
                ;;
            "")
                echo "$(stamp) job=$JOB_ID not in queue, no sentinel yet"
                ;;
            *)
                echo "$(stamp) job=$JOB_ID state=$state"
                ;;
        esac
    else
        fail_streak=$((fail_streak + 1))
        # A failed poll is a connection failure, never a dead job.
        echo "$(stamp) job=$JOB_ID poll failed (streak=$fail_streak); retrying"
    fi

    now=$(date +%s)
    if [ $((now - started)) -ge "$MAX_WATCH_SECONDS" ]; then
        echo "$(stamp) job=$JOB_ID deadline reached with no sentinel; giving up"
        exit 2
    fi
    sleep "$POLL_INTERVAL"
done
