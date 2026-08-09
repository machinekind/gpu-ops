#!/usr/bin/env bash
# Liveness watch for one payload on a rented instance.
#
# Run it with `gpu-ops watch JOB`, which loads the configured values and
# execs this file. It reads them from its own environment and loads nothing.
#
#   0  the payload finished; its exit code is printed
#   1  the payload is gone and left no sentinel
#   2  the instance became unreachable and stayed that way
#   3  the watch hit OPS_MAX_WATCH_SECONDS
#
# Liveness comes from the sentinel file the provisioning wrapper writes, not
# from a remote process list: a process list over ssh is expensive to poll and
# ambiguous when the connection is the thing that failed.
set -uo pipefail

die() { echo "ERROR: $*" >&2; exit 64; }

JOB_ID="${1:-}"
TAIL_LINES="${2:-15}"
[ -n "$JOB_ID" ] || die "usage: watchdog.sh <instance-id> [log-tail-lines]"
case "$JOB_ID" in
    [!0-9]*|*[!0-9A-Za-z_.]*)
        die "an instance id starts with a digit. Got '$JOB_ID'." ;;
esac

: "${VAST_WORKSPACE:?VAST_WORKSPACE is not set}"
: "${OPS_REPO_NAME:?OPS_REPO_NAME is not set; run from the consumer checkout or pass --repo}"
command -v vastai >/dev/null 2>&1 || die "the vastai CLI is not on PATH."

# The CLI reads VASTAI_API_KEY; VAST_API_KEY is the same key under this
# backend's prefix. An already exported value wins.
if [ -z "${VASTAI_API_KEY:-}" ] && [ -n "${VAST_API_KEY:-}" ]; then
    export VASTAI_API_KEY="$VAST_API_KEY"
fi

WORKSPACE="${VAST_WORKSPACE%/}"
CHECKOUT="$WORKSPACE/$OPS_REPO_NAME"
LOG_DIR="$CHECKOUT/${OPS_LOG_DIR:-logs}"
POLL_INTERVAL="${OPS_POLL_INTERVAL:-300}"
MAX_WATCH_SECONDS="${OPS_MAX_WATCH_SECONDS:-172800}"

quote_single() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

resolve() {
    local url hostport
    url="$(vastai ssh-url "$JOB_ID" 2>/dev/null || true)"
    case "$url" in ssh://*) ;; *) return 1 ;; esac
    hostport="${url#ssh://root@}"
    SSH_HOST="${hostport%%:*}"
    SSH_PORT="${hostport##*:}"
    [ -n "$SSH_HOST" ] && [ -n "$SSH_PORT" ]
}

remote() {
    resolve || return 1
    ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 \
        -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
        -p "$SSH_PORT" "root@$SSH_HOST" "$@" 2>/dev/null
}

started="$(date +%s)"
fail_streak=0

echo "$(date -u +%FT%TZ) watching instance $JOB_ID, every ${POLL_INTERVAL}s"

while :; do
    if [ $(( $(date +%s) - started )) -ge "$MAX_WATCH_SECONDS" ]; then
        echo "$(date -u +%FT%TZ) watch ceiling reached; instance $JOB_ID left running"
        exit 3
    fi

    # A destroyed instance is a finished watch, not a failure to report.
    if ! vastai show instance "$JOB_ID" >/dev/null 2>&1; then
        echo "$(date -u +%FT%TZ) instance $JOB_ID no longer exists"
        exit 1
    fi

    out="$(remote "cat $(quote_single "$LOG_DIR")/*$JOB_ID*.exit 2>/dev/null; \
        echo '@@'; pgrep -c -f 'bash .*job-' 2>/dev/null || echo 0")"
    if [ -z "$out" ]; then
        fail_streak=$(( fail_streak + 1 ))
        echo "$(date -u +%FT%TZ) instance $JOB_ID unreachable (streak=$fail_streak)"
        # An ssh failure is inconclusive on its own. Only a run of them counts.
        if [ "$fail_streak" -ge "${VAST_UNREACHABLE_STREAK:-5}" ]; then
            echo "$(date -u +%FT%TZ) unreachable $fail_streak times; giving up"
            exit 2
        fi
        sleep "$POLL_INTERVAL"
        continue
    fi
    fail_streak=0

    rc="${out%%@@*}"
    rc="$(printf '%s' "$rc" | tr -d '[:space:]')"
    procs="${out##*@@}"
    procs="$(printf '%s' "$procs" | tr -d '[:space:]')"

    if [ -n "$rc" ]; then
        echo "$(date -u +%FT%TZ) payload finished, exit $rc"
        remote "tail -q -n $TAIL_LINES $(quote_single "$LOG_DIR")/*$JOB_ID*.out 2>/dev/null" || true
        echo "instance $JOB_ID is still running. Pull what you need, then: gpu-ops cancel $JOB_ID"
        exit 0
    fi

    case "$procs" in
        ''|0) echo "$(date -u +%FT%TZ) no payload process and no sentinel"
              remote "tail -q -n $TAIL_LINES $(quote_single "$LOG_DIR")/*$JOB_ID*.out 2>/dev/null" || true
              exit 1 ;;
    esac

    echo "$(date -u +%FT%TZ) running"
    sleep "$POLL_INTERVAL"
done
