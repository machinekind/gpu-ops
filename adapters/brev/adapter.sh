#!/usr/bin/env bash
# Backend adapter for GPU instances rented through the Brev CLI (NVIDIA Brev).
#
# ops.sh calls this file as: adapter.sh ACTION [ARG...]
#   submit                  the job description arrives in the OPS_* variables
#   status [JOB_ID]
#   logs   JOB_ID [--follow]
#   pull   PATH             a path relative to the checkout root
#   cancel JOB_ID
#   shell  [JOB_ID]
#
# The JOB_ID of this backend is the instance name, which the CLI also uses as
# the ssh alias. There is no queue: submit picks instance types from the
# catalog, creates one, provisions it, starts the payload detached, and
# returns the name. Everything after that reads or ends the same instance.
#
# An instance is billed by the hour from creation to deletion, so nothing is
# left only on the box: the payload writes into the synced checkout and
# `pull` brings it back. There is no spend cap here; `gpu-ops watch` reports
# the payload's end and can stop the box (BREV_STOP_WHEN_DONE), and `cancel`
# deletes it. The listing (`brev ls`) is the truth about what is billing.
#
# A rented box belongs to a third party, so no config file ships to it. The
# handful of values the job needs are forwarded one by one.
set -euo pipefail

die() {
    echo "ERROR: $*" >&2
    exit 1
}

require_env() {
    local var value missing=""
    for var in "$@"; do
        eval "value=\${$var:-}"
        [ -n "$value" ] || missing="$missing $var"
    done
    if [ -n "$missing" ]; then
        echo "ERROR: missing value(s):$missing" >&2
        echo "       Set them in .gpu-ops (project) or .env (site)." >&2
        echo "       .env.example and .gpu-ops.example explain every key." >&2
        exit 1
    fi
}

require_env OPS_REPO_NAME

# The full exclude list: the site floor plus the project's own outputs.
EXCLUDES="${OPS_RSYNC_EXCLUDES:-} ${OPS_RSYNC_EXTRA:-}"

# This list decides what leaves the local disk, and it is checked before
# anything touches the network.
for required in .env .gpu-ops .git; do
    case " $EXCLUDES " in
        *" $required "*) ;;
        *) die "the exclude list must contain $required. Refusing to run. See OPS_RSYNC_EXCLUDES in .env.example." ;;
    esac
done
unset required

command -v brev >/dev/null 2>&1 || die "the brev CLI is not on PATH. brew install brevdev/homebrew-brev/brev"

ADAPTER_DIR="${OPS_ADAPTER_DIR:-$(cd "$(dirname "$0")" && pwd)}"
PROVISION="$ADAPTER_DIR/provision.sh"
STATE_DIR="${OPS_ROOT:-$ADAPTER_DIR/../..}/.ops-state"

# shellcheck disable=SC1091
. "$ADAPTER_DIR/common.sh"

REMOTE_CHECKOUT="$(remote_checkout)"
REMOTE_OPS_DIR="$(remote_workspace)/.ops"
LOG_DIR="$REMOTE_CHECKOUT/${OPS_LOG_DIR:-logs}"

build_rsync_excludes() {
    local pat
    RSYNC_EXCLUDE_ARGS=()
    set -f
    for pat in $EXCLUDES; do
        RSYNC_EXCLUDE_ARGS+=("--exclude=$pat")
    done
    set +f
}

# ----------------------------------------------------------------- renting
# Instance choice: BREV_TYPES names the exact types to try, in order. Without
# it the catalog is filtered by GPU model, count, VRAM, vCPUs, disk, price and
# provider, cheapest first, and the first few matches become the fallback
# chain that `brev create` walks when a type is sold out.

pick_types() {
    if [ -n "${BREV_TYPES:-}" ]; then
        printf '%s' "$BREV_TYPES"
        return 0
    fi
    # One search per accepted model: the unfiltered listing is not the whole
    # catalog, a --gpu-name search is. The arrays are decoded back to back.
    local types name
    types="$(for name in ${BREV_GPU_NAMES:-H100}; do
            brev search gpu --gpu-name "$name" --json 2>/dev/null; echo
        done | python3 -c '
import json, os, sys
text = sys.stdin.read()
rows, dec, pos = [], json.JSONDecoder(), 0
while True:
    while pos < len(text) and text[pos].isspace(): pos += 1
    if pos >= len(text): break
    try:
        obj, pos = dec.raw_decode(text, pos)
    except Exception:
        break
    if isinstance(obj, list): rows.extend(obj)
env = os.environ
names = [n.lower() for n in env.get("BREV_GPU_NAMES", "H100").split()]
gpus = int(env.get("OPS_GPUS", "1") or 1)
min_vcpu = float(env.get("BREV_MIN_VCPU", "0") or 0)
min_vram = float(env.get("BREV_MIN_VRAM", "0") or 0)
min_disk = float(env.get("BREV_MIN_DISK", "0") or 0)
max_price = float(env.get("BREV_MAX_PRICE", "0") or 0)
providers = [p.lower() for p in env.get("BREV_PROVIDER", "").split()]
stoppable = env.get("BREV_STOPPABLE", "0") == "1"
limit = int(env.get("BREV_MAX_CANDIDATES", "6") or 6)
def num(x):
    try: return float(x)
    except Exception: return 0.0
keep = []
for r in rows:
    if not isinstance(r, dict): continue
    g = str(r.get("gpu_name", "")).lower()
    if not any(n in g for n in names): continue
    if num(r.get("gpu_count")) < gpus: continue
    if num(r.get("vcpus")) < min_vcpu: continue
    if num(r.get("vram_per_gpu_gb")) < min_vram: continue
    if min_disk and num(r.get("disk_max_gb")) < min_disk: continue
    price = num(r.get("price_per_hour"))
    if max_price and price > max_price: continue
    if stoppable and not r.get("stoppable"): continue
    if providers:
        p = (str(r.get("cloud", "")) + " " + str(r.get("provider", ""))).lower()
        if not any(x in p for x in providers): continue
    # Fewer GPUs than asked is already excluded; among the rest, exactly the
    # asked count first, then price.
    keep.append((num(r.get("gpu_count")) != gpus, price, str(r.get("type"))))
keep.sort()
seen, out = set(), []
for _, _, t in keep:
    if t not in seen:
        seen.add(t); out.append(t)
print(",".join(out[:limit]))
')"
    [ -n "$types" ] || die "no instance type matched. Loosen BREV_GPU_NAMES, BREV_MIN_VCPU, BREV_MAX_PRICE or BREV_STOPPABLE, or set BREV_TYPES."
    printf '%s' "$types"
}

# A job id must start with a digit and may hold letters, digits, dots,
# underscores and dashes (ops.sh checks it). The stamp makes it unique and
# the job name makes the listing readable.
instance_name() {
    local slug
    slug="$(printf '%s' "${OPS_JOB_NAME:-job}" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9' '-' | sed 's/^-*//; s/-*$//; s/--*/-/g' | cut -c1-24)"
    printf '%s-%s' "$(date +%Y%m%d%H%M%S)" "${slug:-job}"
}

create_instance() {
    local name="$1" types="$2" startup="${BREV_STARTUP_SCRIPT:-}" out
    local -a args
    args=(create "$name" --type "$types" --timeout "${BREV_READY_TIMEOUT:-900}")
    [ "${BREV_JUPYTER:-0}" = 1 ] || args+=(--jupyter=false)
    if [ -n "$startup" ]; then
        case "$startup" in /*) ;; *) startup="$OPS_REPO/$startup" ;; esac
        [ -f "$startup" ] || die "BREV_STARTUP_SCRIPT names a file that does not exist."
        args+=(--startup-script "@$startup")
    fi
    echo "trying types: $types" >&2
    # The CLI prints progress and the created name; all of it goes to stderr
    # here, because submit's stdout is the instance name and nothing else.
    if ! brev "${args[@]}" >&2 2>&1 < /dev/null; then
        case "$(instance_state "$name")" in
            MISSING|UNKNOWN) die "no instance was created. Check the catalog: brev search gpu --gpu-name H100" ;;
            *) die "instance $name exists but create reported failure. Inspect it: brev ls; delete it: brev delete $name" ;;
        esac
    fi
    case "$(instance_state "$name")" in
        MISSING) die "create returned but instance $name is not listed. Check: brev ls" ;;
    esac
}

wait_ready() {
    local name="$1" deadline waited=0 step=15
    deadline="${BREV_READY_TIMEOUT:-900}"
    brev refresh >/dev/null 2>&1 || true
    while [ "$waited" -lt "$deadline" ]; do
        if remote "$name" true >/dev/null 2>&1; then
            return 0
        fi
        sleep "$step"
        waited=$(( waited + step ))
        [ $(( waited % 60 )) -eq 0 ] && brev refresh >/dev/null 2>&1 || true
    done
    die "instance $name never accepted ssh. Inspect: brev ls; brev shell $name; delete: gpu-ops cancel $name"
}

# ------------------------------------------------------------------ actions

action_submit() {
    [ -n "${OPS_REPO:-}" ] || die "OPS_REPO is not set; run this through ops.sh."
    [ -n "${OPS_PAYLOAD:-}" ] || die "OPS_PAYLOAD is not set; run this through ops.sh."
    [ -f "$PROVISION" ] || die "missing $PROVISION"

    local types id stamp job_local vars_local
    types="$(pick_types)"
    id="$(instance_name)"
    create_instance "$id" "$types"
    echo "instance $id created" >&2
    mkdir -p "$STATE_DIR"
    echo "$(date -u +%FT%TZ) $id" >> "$STATE_DIR/brev-instances.log"
    wait_ready "$id"
    echo "instance $id reachable" >&2

    remote "$id" "mkdir -p $(quote_single "$REMOTE_CHECKOUT") $(quote_single "$REMOTE_OPS_DIR") $(quote_single "$LOG_DIR")" \
        || die "could not create the working directories on instance $id."

    # rsync chatter goes to stderr, here and below.
    build_rsync_excludes
    remote_rsync "$id" --delete ${RSYNC_EXCLUDE_ARGS[@]+"${RSYNC_EXCLUDE_ARGS[@]}"} \
        "$OPS_REPO/" "$SSH_ALIAS:$REMOTE_CHECKOUT/" >&2 \
        || die "the checkout did not sync to instance $id."

    stamp="$(date +%Y%m%d-%H%M%S)"
    job_local="$(mktemp -t opsjob)"
    vars_local="$(mktemp -t opsvars)"
    trap 'rm -f "${job_local:-}" "${vars_local:-}"' EXIT

    {
        echo "export OPS_JOB_NAME=$(quote_single "${OPS_JOB_NAME:-job}")"
        echo "export JOB_ID=$(quote_single "$id")"
        # Expanded on the box, so the remote home never has to be known here.
        echo "export WORKDIR=\"$(remote_checkout_expr)\""
        echo "export OPS_LOG_DIR=$(quote_single "${OPS_LOG_DIR:-logs}")"
        echo "export OPS_GPUS=$(quote_single "${OPS_GPUS:-1}")"
        [ -n "${OPS_PROJECT_DIR:-}" ] && echo "export OPS_PROJECT_DIR=$(quote_single "$OPS_PROJECT_DIR")"
        [ -n "${BREV_PYTHON:-}" ] && echo "export BREV_PYTHON=$(quote_single "$BREV_PYTHON")"
        [ -n "${OPS_TRACKING_API_KEY:-}" ] && echo "export OPS_TRACKING_API_KEY=$(quote_single "$OPS_TRACKING_API_KEY")"
        [ -n "${OPS_TRACKING_MODE:-}" ] && echo "export OPS_TRACKING_MODE=$(quote_single "$OPS_TRACKING_MODE")"
        if [ -f "${OPS_EXPORTS_FILE:-}" ]; then
            while IFS='=' read -r k v; do
                [ -n "$k" ] || continue
                echo "export $k=$(quote_single "$v")"
            done < "$OPS_EXPORTS_FILE"
        fi
    } > "$vars_local"
    chmod 600 "$vars_local" 2>/dev/null || true

    # The runner is a wrapper: the payload is called where it sits in the
    # checkout, never inlined, so it still finds its own repository.
    {
        echo '#!/usr/bin/env bash'
        echo "OPS_VARS_FILE=\"\$HOME/$REMOTE_OPS_DIR/vars-$stamp.sh\""
        case "$REMOTE_OPS_DIR" in /*) echo "OPS_VARS_FILE=$(quote_single "$REMOTE_OPS_DIR/vars-$stamp.sh")" ;; esac
        echo 'export OPS_VARS_FILE'
        cat "$PROVISION"
        printf '\nbash "$WORKDIR"/%s\n' "$(quote_single "$OPS_PAYLOAD")"
    } > "$job_local"

    # No --chmod: macOS openrsync rejects it. Both files are created 0600
    # locally and -a carries the mode.
    remote_rsync "$id" "$job_local" "$SSH_ALIAS:$REMOTE_OPS_DIR/job-$stamp.sh" >&2 \
        || die "the job script did not sync to instance $id."
    remote_rsync "$id" "$vars_local" "$SSH_ALIAS:$REMOTE_OPS_DIR/vars-$stamp.sh" >&2 \
        || die "the job variables did not sync to instance $id."
    rm -f "$job_local" "$vars_local"
    trap - EXIT

    # Detached, so the ssh session ending does not end the run. The log name
    # carries the instance name, which is what `logs` globs for.
    local logfile="$LOG_DIR/${OPS_JOB_NAME:-job}-$id.out"
    remote "$id" "cd $(quote_single "$REMOTE_CHECKOUT") && \
        rm -f $(quote_single "$LOG_DIR")/*$id*.exit && \
        (setsid nohup bash $(quote_single "$REMOTE_OPS_DIR/job-$stamp.sh") \
            > $(quote_single "$logfile") 2>&1 < /dev/null &) && echo started" \
        >/dev/null || die "the payload did not start on instance $id."

    printf '%s\n' "$id"
}

action_status() {
    local id="${1:-}"
    if [ -n "$id" ]; then
        echo "listed as: $(instance_state "$id")"
        echo "--- payload ---"
        remote "$id" "pgrep -af 'bash .*job-' | head -5; \
            echo '--- exit ---'; cat $(quote_single "$LOG_DIR")/*$id*.exit 2>/dev/null; true" 2>/dev/null || true
    else
        brev ls 2>/dev/null || true
    fi
}

action_logs() {
    local id="" follow=0 arg
    for arg in "$@"; do
        case "$arg" in
            --follow|-f) follow=1 ;;
            *) [ -z "$id" ] && id="$arg" ;;
        esac
    done
    [ -n "$id" ] || die "logs needs an instance name."
    # -q suppresses tail's "==> path <==" banner, which would print the
    # resolved remote path into the terminal and from there into notes.
    if [ "$follow" -eq 1 ]; then
        resolve_instance "$id" || exit 1
        exec ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 "$SSH_ALIAS" \
            "tail -q -f $(quote_single "$LOG_DIR")/*$id*.out 2>/dev/null"
    fi
    remote "$id" "tail -q -n 60 $(quote_single "$LOG_DIR")/*$id*.out 2>/dev/null; \
        echo '--- exit ---'; cat $(quote_single "$LOG_DIR")/*$id*.exit 2>/dev/null; true"
}

action_pull() {
    # The dispatcher hands `pull --job NAME` over as a second argument, after
    # the path. It wins over BREV_INSTANCE, as it does on the vast backend.
    local rel="${1:-}" id="${2:-${BREV_INSTANCE:-}}"
    [ -n "$rel" ] || die "pull needs a path relative to the checkout root."
    [ -n "$id" ] || die "pull needs an instance: gpu-ops pull --job <name> <path>, or BREV_INSTANCE=<name>"
    case "$rel" in
        /*|*..*) die "pull takes a path inside the checkout, not '$rel'." ;;
    esac
    # Into this repository's ignored state dir, never the consumer checkout:
    # logs carry host names and paths, and that checkout must not gain them.
    local dest_root dest
    dest_root="${OPS_ROOT:-$ADAPTER_DIR/../..}/.ops-state/pulled"
    dest="$dest_root/$(dirname "$rel")"
    mkdir -p "$dest"
    resolve_instance "$id" || exit 1
    remote_rsync "$id" "$SSH_ALIAS:$REMOTE_CHECKOUT/$rel" "$dest/" || return 1
    echo "pulled to $dest_root/$rel"
}

action_cancel() {
    local id="${1:-}" state
    [ -n "$id" ] || die "cancel needs an instance name."
    brev delete "$id" < /dev/null >/dev/null 2>&1 \
        || die "could not delete instance $id. Check it by hand: brev ls"
    # A missed delete bills by the hour, so trust the listing, not the call.
    sleep 15
    state="$(instance_state "$id")"
    case "$state" in
        MISSING|DELETING|DELETED|DESTROYING) echo "instance $id deleted" ;;
        UNKNOWN) echo "instance $id: delete requested, listing unavailable; confirm with: brev ls" ;;
        *) die "instance $id is still listed as $state after delete. Retry: brev delete $id" ;;
    esac
}

action_shell() {
    local id="${1:-${BREV_INSTANCE:-}}"
    [ -n "$id" ] || die "shell needs an instance: gpu-ops shell <name>"
    resolve_instance "$id" || exit 1
    exec ssh -o StrictHostKeyChecking=accept-new "$SSH_ALIAS"
}

ACTION="${1:-}"
[ -n "$ACTION" ] || die "no action given; run this through ops.sh."
shift || true

case "$ACTION" in
    submit) action_submit "$@" ;;
    status) action_status "$@" ;;
    logs)   action_logs "$@" ;;
    pull)   action_pull "$@" ;;
    cancel) action_cancel "$@" ;;
    shell)  action_shell "$@" ;;
    *) die "unknown action '$ACTION'." ;;
esac
