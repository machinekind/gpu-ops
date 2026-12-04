#!/usr/bin/env bash
# Spend cap. Destroys a rented instance once its deadline passes.
#
#   reaper.sh <instance-id> <deadline-file>
#
# The deadline file holds one epoch second. Polling the clock beats sleeping
# once for the whole window: a suspended laptop cannot stretch the deadline.
#
#   extend:  echo $(( $(date +%s) + 3600 )) > <deadline-file>
#   cancel:  rm <deadline-file>          the instance is then left running
#
# It fires on time with no warning, so size the window for the whole session.
#
# Before the destroy it tries once to pull the paths in OPS_WATCH_PULL,
# because nothing on the box survives the destroy. That pull has a hard time
# limit, VAST_REAPER_PULL_TIMEOUT seconds for all paths together, and its
# outcome is only logged. The destroy follows whatever happened.
set -uo pipefail

ID="${1:?usage: reaper.sh <instance-id> <deadline-file>}"
FILE="${2:?usage: reaper.sh <instance-id> <deadline-file>}"
POLL="${VAST_REAPER_POLL:-30}"
PULL_TIMEOUT="${VAST_REAPER_PULL_TIMEOUT:-300}"
case "$PULL_TIMEOUT" in ''|*[!0-9]*) PULL_TIMEOUT=300 ;; esac
# OPS_WATCH_PULL and OPS_ADAPTER_DIR come from the adapter that spawned this.
# A reaper started by hand finds the adapter next to itself, and pulls
# nothing unless OPS_WATCH_PULL and the adapter's own values are exported.
ADAPTER="${OPS_ADAPTER_DIR:-$(cd "$(dirname "$0")" && pwd)}/adapter.sh"

# Normally inherited from the adapter that spawned this, but the mapping is
# repeated for a reaper started by hand. An already exported value wins.
if [ -z "${VASTAI_API_KEY:-}" ] && [ -n "${VAST_API_KEY:-}" ]; then
    export VASTAI_API_KEY="$VAST_API_KEY"
fi

log() { echo "[$(date -u +%FT%TZ)] $*"; }

# The last pull. A dead box must not hold up the destroy, so each path runs
# under an alarm, and the alarms share one budget: a path gets only the
# seconds the earlier paths left over. The alarm ends the adapter. A transfer
# it had started ends on its own when the box is destroyed. The adapter's
# error text stays in this reaper's log, which lives in the state directory.
last_pull() {
    local rel began left
    [ -n "${OPS_WATCH_PULL:-}" ] || return 0
    log "deadline reached; pulling first, ${PULL_TIMEOUT}s at most: $OPS_WATCH_PULL"
    began="$(date +%s)"
    # No globbing while the list is split: a pattern in it is for the remote
    # side.
    set -f
    for rel in $OPS_WATCH_PULL; do
        left=$(( PULL_TIMEOUT - ( $(date +%s) - began ) ))
        if [ "$left" -le 0 ]; then
            log "out of time; $rel not pulled"
            continue
        fi
        if perl -e 'alarm shift; exec @ARGV' "$left" \
            bash "$ADAPTER" pull "$rel" "$ID" >/dev/null; then
            log "pulled $rel"
        else
            log "pull of $rel failed or ran out of time"
        fi
    done
    set +f
    return 0
}

pulled=0

log "armed for instance $ID"

while :; do
    if [ ! -f "$FILE" ]; then
        log "deadline file removed: cancelled, instance $ID left running"
        exit 0
    fi
    deadline="$(cat "$FILE" 2>/dev/null || echo 0)"
    case "$deadline" in ''|*[!0-9]*) deadline=0 ;; esac

    # Stop if the instance is already gone, so a destroyed box does not leave
    # a reaper polling for hours.
    if ! vastai show instance "$ID" >/dev/null 2>&1; then
        log "instance $ID no longer exists; standing down"
        rm -f "$FILE"
        exit 0
    fi

    if [ "$(date +%s)" -ge "$deadline" ]; then
        # Once only: a destroy that has to be retried does not pull again.
        if [ "$pulled" -eq 0 ]; then
            pulled=1
            last_pull
        fi
        log "deadline reached; destroying instance $ID"
        # --yes, or the CLI asks for confirmation and aborts WITH EXIT 0 on
        # redirected stdin: this loop would then report success and delete
        # the deadline file while the instance keeps billing. Trust the
        # listing, not the call, before standing down.
        vastai destroy instance "$ID" --yes >/dev/null 2>&1 || true
        sleep 15
        if ! vastai show instance "$ID" >/dev/null 2>&1; then
            log "instance $ID destroyed"
            rm -f "$FILE"
            exit 0
        fi
        log "destroy did not take; retrying in ${POLL}s"
    fi
    sleep "$POLL"
done
