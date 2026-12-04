#!/usr/bin/env bash
# Liveness watch for one payload on a Brev instance.
#
# Run it with `gpu-ops watch JOB`, which loads the configured values and
# execs this file. It reads them from its own environment and loads nothing.
#
#   0  the payload finished; its exit code is printed
#   1  the payload is gone and left no sentinel, or the instance is gone
#   2  the instance became unreachable and stayed that way
#   3  the watch hit OPS_MAX_WATCH_SECONDS
#
# Liveness comes from the sentinel file the provisioning wrapper writes, not
# from a remote process list: a process list over ssh is expensive to poll and
# ambiguous when the connection is the thing that failed.
#
# An instance bills by the hour whether or not the payload is still running,
# so a finished payload is reported loudly and, with BREV_STOP_WHEN_DONE=1,
# the instance is stopped (disk kept) when its type allows it.
set -uo pipefail

die() { echo "ERROR: $*" >&2; exit 64; }

JOB_ID="${1:-}"
TAIL_LINES="${2:-15}"
[ -n "$JOB_ID" ] || die "usage: watchdog.sh <instance-name> [log-tail-lines]"
case "$JOB_ID" in
    *[!0-9A-Za-z_.-]*) die "an instance name is letters, digits, dots, dashes. Got '$JOB_ID'." ;;
esac

: "${OPS_REPO_NAME:?OPS_REPO_NAME is not set; run from the consumer checkout or pass --repo}"
command -v brev >/dev/null 2>&1 || die "the brev CLI is not on PATH."

# shellcheck disable=SC1091
. "$(dirname "$0")/common.sh"

CHECKOUT="$(remote_checkout)"
LOG_DIR="$CHECKOUT/${OPS_LOG_DIR:-logs}"
POLL_INTERVAL="${OPS_POLL_INTERVAL:-300}"
MAX_WATCH_SECONDS="${OPS_MAX_WATCH_SECONDS:-172800}"

started="$(date +%s)"
fail_streak=0

echo "$(date -u +%FT%TZ) watching instance $JOB_ID, every ${POLL_INTERVAL}s"

while :; do
    if [ $(( $(date +%s) - started )) -ge "$MAX_WATCH_SECONDS" ]; then
        echo "$(date -u +%FT%TZ) watch ceiling reached; instance $JOB_ID left running"
        exit 3
    fi

    # A deleted instance is a finished watch, not a failure to report. The
    # listing can fail on a transient API error, which says nothing about
    # the box, so only a definite "not listed" counts.
    state="$(instance_state "$JOB_ID")"
    case "$state" in
        MISSING)
            echo "$(date -u +%FT%TZ) instance $JOB_ID is not listed any more"
            exit 1 ;;
    esac

    out="$(remote "$JOB_ID" "cat $(quote_single "$LOG_DIR")/*$JOB_ID*.exit 2>/dev/null; \
        echo '@@'; pgrep -c -f 'bash .*job-' 2>/dev/null || echo 0" 2>/dev/null)"
    if [ -z "$out" ]; then
        fail_streak=$(( fail_streak + 1 ))
        echo "$(date -u +%FT%TZ) instance $JOB_ID unreachable (streak=$fail_streak, listed as ${state:-?})"
        # An ssh failure is inconclusive on its own. Only a run of them counts.
        if [ "$fail_streak" -ge "${BREV_UNREACHABLE_STREAK:-5}" ]; then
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
        remote "$JOB_ID" "tail -q -n $TAIL_LINES $(quote_single "$LOG_DIR")/*$JOB_ID*.out 2>/dev/null" || true
        if [ "${BREV_STOP_WHEN_DONE:-0}" = 1 ]; then
            if brev stop "$JOB_ID" >/dev/null 2>&1; then
                echo "instance $JOB_ID stopped, disk kept. Start it again to pull: brev start $JOB_ID"
            else
                echo "instance $JOB_ID could not be stopped (its type may not allow it); it is STILL BILLING."
            fi
        fi
        echo "Pull what you need, then: gpu-ops cancel $JOB_ID"
        exit 0
    fi

    case "$procs" in
        ''|0) echo "$(date -u +%FT%TZ) no payload process and no sentinel"
              remote "$JOB_ID" "tail -q -n $TAIL_LINES $(quote_single "$LOG_DIR")/*$JOB_ID*.out 2>/dev/null" || true
              exit 1 ;;
    esac

    echo "$(date -u +%FT%TZ) running"
    sleep "$POLL_INTERVAL"
done
