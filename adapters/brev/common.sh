#!/usr/bin/env bash
# Helpers shared by adapter.sh and watchdog.sh of the brev backend. Sourced;
# defines functions only, runs nothing.
#
# A Brev instance is addressed by its name. The brev CLI writes an ssh
# config entry per instance (`brev refresh` regenerates them), so plain ssh
# and rsync reach the box through that alias and no address is handled here.

# Wrap a value in single quotes for a remote shell, escaping any it holds.
quote_single() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# The checkout's directory on the box. BREV_WORKSPACE is relative to the
# login user's home unless it starts with a slash, so the remote user name
# and home never have to be known here.
remote_workspace() {
    local ws="${BREV_WORKSPACE:-work}"
    printf '%s' "${ws%/}"
}

remote_checkout() {
    printf '%s/%s' "$(remote_workspace)" "$OPS_REPO_NAME"
}

# The same path as a string the remote shell expands, for the variables file.
remote_checkout_expr() {
    local ws
    ws="$(remote_workspace)"
    case "$ws" in
        /*) printf '%s/%s' "$ws" "$OPS_REPO_NAME" ;;
        *)  printf '$HOME/%s/%s' "$ws" "$OPS_REPO_NAME" ;;
    esac
}

# Sets SSH_ALIAS to the ssh config entry for an instance, or fails. The CLI
# names the entry after the instance, with a "-host" variant for the VM
# itself when the instance runs a container; BREV_SSH_SUFFIX picks one
# explicitly. A missing entry is refreshed once.
_alias_known() {
    local h
    h="$(ssh -G "$1" 2>/dev/null | awk '$1=="hostname"{print $2; exit}')"
    [ -n "$h" ] && [ "$h" != "$1" ]
}

resolve_instance() {
    local name="$1" cand attempt
    for attempt in 1 2; do
        for cand in "$name${BREV_SSH_SUFFIX:-}" "$name" "$name-host"; do
            if _alias_known "$cand"; then
                SSH_ALIAS="$cand"
                return 0
            fi
        done
        [ "$attempt" -eq 1 ] && brev refresh >/dev/null 2>&1
    done
    echo "ERROR: no ssh config entry for instance $name. Check: brev ls; brev refresh" >&2
    return 1
}

# ssh with keepalives: a box can accept the connection and then stall, which
# a connect timeout does not bound.
remote() {
    local name="$1"; shift
    resolve_instance "$name" || return 1
    ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 \
        -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
        "$SSH_ALIAS" "$@"
}

# rsync through the same alias. The caller writes "$SSH_ALIAS:path" after
# calling resolve_instance, exactly as with a host name.
remote_rsync() {
    local name="$1"; shift
    resolve_instance "$name" || return 1
    rsync -az --timeout="${OPS_RSYNC_TIMEOUT:-900}" \
        -e "ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15" "$@"
}

# Prints the instance's state from the CLI listing: its status word when
# listed, MISSING when the listing is fine and does not hold it, UNKNOWN
# when the listing itself failed. A transient API error must never read as
# a destroyed box.
instance_state() {
    local name="$1" out
    out="$(brev ls --json 2>/dev/null)" || { echo UNKNOWN; return 0; }
    [ -n "$out" ] || { echo UNKNOWN; return 0; }
    printf '%s' "$out" | python3 -c '
import json, sys
name = sys.argv[1]
try:
    data = json.load(sys.stdin)
except Exception:
    print("UNKNOWN"); sys.exit(0)
def walk(x):
    if isinstance(x, dict):
        if x.get("name") == name or x.get("id") == name:
            yield x
        for v in x.values():
            yield from walk(v)
    elif isinstance(x, list):
        for v in x:
            yield from walk(v)
for inst in walk(data):
    st = inst.get("status") or inst.get("state") or inst.get("instanceStatus") or "LISTED"
    print(str(st).upper()); sys.exit(0)
print("MISSING")
' "$name" 2>/dev/null || echo UNKNOWN
}
