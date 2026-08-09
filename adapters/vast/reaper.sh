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
set -uo pipefail

ID="${1:?usage: reaper.sh <instance-id> <deadline-file>}"
FILE="${2:?usage: reaper.sh <instance-id> <deadline-file>}"
POLL="${VAST_REAPER_POLL:-30}"

# Normally inherited from the adapter that spawned this, but the mapping is
# repeated for a reaper started by hand. An already exported value wins.
if [ -z "${VASTAI_API_KEY:-}" ] && [ -n "${VAST_API_KEY:-}" ]; then
    export VASTAI_API_KEY="$VAST_API_KEY"
fi

log() { echo "[$(date -u +%FT%TZ)] $*"; }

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
