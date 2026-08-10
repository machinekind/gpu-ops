#!/usr/bin/env bash
# Liveness checker for one submitted job.
#
#   watchdog.sh <job-id> [log-tail-lines]
#
# It decides that a job has finished by finding the sentinel exit file the
# job writes when its payload ends, whatever the outcome. It never lists
# remote processes: a missing process is ambiguous, a sentinel file is not.
#
# The scheduler is the only thing polled while the job runs: squeue and
# sacct talk to the controller and never touch the shared filesystem. The
# sentinel is read only after the scheduler reports a terminal state. The
# ordering is deliberate: a read on a hung parallel filesystem sticks in
# uninterruptible sleep, survives every signal including KILL, and counts
# against the account's process limit until an administrator intervenes.
# Reading once per job instead of once per cycle keeps that risk to a
# handful of touches, and the probe guard keeps the worst case to one
# stuck process, ever, instead of one per cycle for two days.
#
# Run it with `gpu-ops watch JOB`, which loads the configured values and
# execs this file. It reads them from its own environment and loads nothing.
#
# Exit codes:
#   the payload's own exit code, when the sentinel is found
#   2  terminal state but no sentinel, or the watch deadline passed
#   3  the remote side looks wedged; polling stopped on purpose

set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }

: "${SLURM_REMOTE_USER:?SLURM_REMOTE_USER is not set}"
: "${SLURM_REMOTE_HOST:?SLURM_REMOTE_HOST is not set}"

DEST="$SLURM_REMOTE_USER@$SLURM_REMOTE_HOST"
SSH_OPTS="${SLURM_SSH_OPTS:--o BatchMode=yes}"
# Keepalives, after the configured options so a configured value wins: ssh
# takes the first occurrence of an option.
SSH_OPTS="$SSH_OPTS -o ServerAliveInterval=15 -o ServerAliveCountMax=4"

# A login host caps concurrent sessions, and that budget is shared with
# everyone else using the same account, so the default cadence is slow on
# purpose. Sentinel files answer late just as well as early.
POLL_INTERVAL="${OPS_POLL_INTERVAL:-1800}"
# Hard ceiling on one watch, so a forgotten watchdog cannot poll forever.
MAX_WATCH_SECONDS="${OPS_MAX_WATCH_SECONDS:-172800}"
# A login host can accept the connection and then stall; a connect timeout
# does not bound that. Every remote call gets a hard alarm instead.
SSH_TIMEOUT="${OPS_SSH_TIMEOUT:-75}"
# Stop after this many polls in a row died on that alarm. An accepted
# connection that never answers is how a wedged filesystem presents, and
# every retry against one can abandon an unkillable process on the login
# host. Stopping is the only mitigation: nothing kills uninterruptible I/O.
TIMEOUT_LIMIT="${OPS_WATCH_TIMEOUT_LIMIT:-3}"
# How many probes may find no sentinel, after the scheduler says the job is
# over, before this gives up on the file appearing at all.
SENTINEL_GRACE="${OPS_SENTINEL_GRACE:-3}"
# Between sentinel probes. Short, and not the poll interval: the job is
# already over, only the file write can be lagging.
SENTINEL_SLEEP=60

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

# Scheduler only: squeue answers for a queued or running job, sacct for one
# that already left the queue. Both talk to the controller over RPC and
# neither goes near the shared filesystem.
poll_state() {
    run_ssh "
        squeue -h -j '$JOB_ID' -o '%T' 2>/dev/null \
          || sacct -n -X -j '$JOB_ID' --format=State 2>/dev/null \
          || true
    "
}

# The one storage read, guarded so at most one is ever in flight. Each
# reader writes its own pid to the login host's local tmp first (never the
# shared filesystem), and /proc answers even when the filesystem does not,
# so a reader stuck since the last probe is detected without touching
# storage; the comm check keeps a recycled pid from counting as stuck. On
# a hang the pid file is never removed, which is exactly the signal.
probe_sentinel() {
    run_ssh "
        p=\"\${XDG_RUNTIME_DIR:-/tmp}/gpu-ops-watch-$JOB_ID.pid\"
        pid=\$(cat \"\$p\" 2>/dev/null)
        case \"\$(cat \"/proc/\$pid/comm\" 2>/dev/null)\" in
            cat|tail|bash)
                echo '<<<busy>>>'
                ;;
            *)
                echo '<<<sentinel>>>'
                bash -c \"echo \\\$\\\$ > '\$p'; exec cat '$LOG_DIR'/*'$JOB_ID'*.exit\" 2>/dev/null
                echo '<<<log>>>'
                bash -c \"echo \\\$\\\$ > '\$p'; exec tail -q -n $TAIL_LINES '$LOG_DIR'/*'$JOB_ID'*.out\" 2>/dev/null
                rm -f \"\$p\"
                true
                ;;
        esac
    "
}

section() {
    printf '%s\n' "$2" | awk -v s="<<<$1>>>" '
        $0 ~ "^" s "$" { on = 1; next }
        /^<<</ { on = 0 }
        on { print }
    '
}

# 142 is 128+SIGALRM: our own alarm killed the local client while the far
# end sat on an accepted connection. Anything else is an ordinary
# connection failure, which creates nothing remote and is free to retry.
# Returns 1 when the alarm streak says to stop watching.
note_failure() {
    local rc="$1"
    if [ "$rc" -eq 142 ]; then
        alarm_streak=$((alarm_streak + 1))
        echo "$(stamp) job=$JOB_ID remote call hit the ${SSH_TIMEOUT}s alarm (streak=$alarm_streak)"
        if [ "$alarm_streak" -ge "$TIMEOUT_LIMIT" ]; then
            echo "$(stamp) job=$JOB_ID $alarm_streak calls in a row answered nothing before the alarm."
            echo "  That is how a wedged filesystem presents, and a process stuck in its I/O"
            echo "  cannot be killed by anyone. Polling stopped so this watch does not pile"
            echo "  more of them onto the account. Check later with: gpu-ops status $JOB_ID"
            return 1
        fi
    else
        fail_streak=$((fail_streak + 1))
        echo "$(stamp) job=$JOB_ID poll failed rc=$rc (streak=$fail_streak); retrying"
    fi
    return 0
}

echo "$(stamp) watchdog up: job=$JOB_ID interval=${POLL_INTERVAL}s"

started=$(date +%s)
fail_streak=0
alarm_streak=0
empty_streak=0
terminal=0
misses=0

while :; do
    now=$(date +%s)
    if [ $((now - started)) -ge "$MAX_WATCH_SECONDS" ]; then
        echo "$(stamp) job=$JOB_ID deadline reached with no sentinel; giving up"
        exit 2
    fi

    if [ "$terminal" -eq 0 ]; then
        rc=0
        out=$(poll_state 2>/dev/null) || rc=$?
        if [ "$rc" -ne 0 ]; then
            note_failure "$rc" || exit 3
            sleep "$POLL_INTERVAL"
            continue
        fi
        alarm_streak=0
        fail_streak=0
        state=$(printf '%s\n' "$out" | head -1 | tr -d '[:space:]')
        case "$state" in
            COMPLETED|FAILED|CANCELLED*|TIMEOUT|OUT_OF_MEMORY|NODE_FAIL|PREEMPTED|BOOT_FAIL)
                echo "$(stamp) job=$JOB_ID scheduler state=$state; fetching the sentinel"
                terminal=1
                ;;
            "")
                # One empty answer can be a controller hiccup. Two in a row
                # means the job is in neither the queue nor the accounting,
                # and the sentinel is the only place left to look.
                empty_streak=$((empty_streak + 1))
                if [ "$empty_streak" -ge 2 ]; then
                    echo "$(stamp) job=$JOB_ID not in queue or accounting; fetching the sentinel"
                    terminal=1
                else
                    echo "$(stamp) job=$JOB_ID not in queue; confirming on the next poll"
                fi
                ;;
            *)
                empty_streak=0
                echo "$(stamp) job=$JOB_ID state=$state"
                ;;
        esac
        if [ "$terminal" -eq 0 ]; then
            sleep "$POLL_INTERVAL"
            continue
        fi
    fi

    rc=0
    out=$(probe_sentinel 2>/dev/null) || rc=$?
    if [ "$rc" -ne 0 ]; then
        note_failure "$rc" || exit 3
        sleep "$SENTINEL_SLEEP"
        continue
    fi
    alarm_streak=0
    fail_streak=0

    case "$out" in
        *'<<<busy>>>'*)
            echo "$(stamp) job=$JOB_ID the previous storage probe is still running on the login host."
            echo "  The shared filesystem looks wedged. Polling stopped: nothing can kill a"
            echo "  process stuck in uninterruptible I/O, and each retry would abandon one"
            echo "  more. The job's outcome is safe in the sentinel file; read it once the"
            echo "  storage recovers, with: gpu-ops logs $JOB_ID"
            exit 3
            ;;
    esac

    sentinel=$(section sentinel "$out" | tr -d '[:space:]')
    case "$sentinel" in
        '')
            misses=$((misses + 1))
            if [ "$misses" -ge "$SENTINEL_GRACE" ]; then
                echo "$(stamp) job=$JOB_ID is over but wrote no sentinel in $misses probes."
                echo "  The payload was likely killed before its exit trap ran. The scheduler's"
                echo "  own verdict: gpu-ops status $JOB_ID"
                section log "$out"
                exit 2
            fi
            echo "$(stamp) job=$JOB_ID over, no sentinel yet (probe $misses/$SENTINEL_GRACE)"
            ;;
        *[!0-9]*)
            echo "$(stamp) job=$JOB_ID sentinel is not a number: $sentinel"
            section log "$out"
            exit 2
            ;;
        *)
            echo "$(stamp) job=$JOB_ID finished rc=$sentinel"
            section log "$out"
            exit "$sentinel"
            ;;
    esac
    sleep "$SENTINEL_SLEEP"
done
