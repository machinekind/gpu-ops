#!/usr/bin/env bash
# Backend adapter for rented GPU instances reached over ssh.
#
# ops.sh calls this file as: adapter.sh ACTION [ARG...]
#   submit                  the job description arrives in the OPS_* variables
#   status [JOB_ID]
#   logs   JOB_ID [--follow]
#   pull   PATH [JOB_ID]    a path relative to the checkout root
#   cancel JOB_ID
#   shell
#
# The JOB_ID of this backend is the instance id. There is no queue: submit
# rents a machine, provisions it, starts the payload detached, and returns
# that id. Everything after that reads or ends the same instance.
#
# An instance is disposable and billed by the hour, so two rules shape this
# file. Nothing is left only on the box: the payload writes into the synced
# checkout and `pull` brings it back. `gpu-ops watch` pulls the paths in
# OPS_WATCH_PULL while the job runs, and the spend cap pulls them one last
# time before it destroys the box. And nothing runs unbounded: every submit
# arms a deadline that destroys the instance even if the payload never
# finishes.
#
# A rented box belongs to a third party, so no config file ships to it. The
# handful of values the job needs are forwarded one by one; in particular no
# SLURM_* value ever reaches an instance.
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

require_env VAST_IMAGE VAST_GPU_NAME VAST_MAX_DPH VAST_WORKSPACE OPS_REPO_NAME

# The full exclude list: the site floor plus the project's own outputs.
EXCLUDES="${OPS_RSYNC_EXCLUDES:-} ${OPS_RSYNC_EXTRA:-}"

# Same rule as the other backend: this list decides what leaves the local
# disk, and it is checked before anything touches the network.
for required in .env .gpu-ops .git; do
    case " $EXCLUDES " in
        *" $required "*) ;;
        *) die "the exclude list must contain $required. Refusing to run. See OPS_RSYNC_EXCLUDES in .env.example." ;;
    esac
done
unset required

command -v vastai >/dev/null 2>&1 || die "the vastai CLI is not on PATH. pip install --user vastai"

# The CLI reads VASTAI_API_KEY; VAST_API_KEY is that key under this
# backend's own prefix. An already exported value wins, and with neither
# the CLI falls back to its stored key.
if [ -z "${VASTAI_API_KEY:-}" ] && [ -n "${VAST_API_KEY:-}" ]; then
    export VASTAI_API_KEY="$VAST_API_KEY"
fi

ADAPTER_DIR="${OPS_ADAPTER_DIR:-$(cd "$(dirname "$0")" && pwd)}"
PROVISION="$ADAPTER_DIR/provision.sh"
STATE_DIR="${OPS_ROOT:-$ADAPTER_DIR/../..}/.ops-state"

WORKSPACE="${VAST_WORKSPACE%/}"
REMOTE_CHECKOUT="$WORKSPACE/$OPS_REPO_NAME"
REMOTE_OPS_DIR="$WORKSPACE/.ops"
LOG_DIR="$REMOTE_CHECKOUT/${OPS_LOG_DIR:-logs}"

SSH_TIMEOUT="${OPS_SSH_TIMEOUT:-90}"
RSYNC_TIMEOUT="${OPS_RSYNC_TIMEOUT:-900}"

# Wrap a value in single quotes for a remote shell, escaping any it holds.
quote_single() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# --------------------------------------------------------------- addressing
# `vastai show instance` prints an sshN.vast.ai proxy address. That proxy can
# refuse every attempt while the instance itself is healthy, so the direct
# mapping is the only one used here. `ssh-url` prints it as ssh://root@IP:PORT.

instance_ssh_url() {
    local id="$1" url
    url="$(vastai ssh-url "$id" 2>/dev/null || true)"
    case "$url" in
        ssh://*) printf '%s' "$url" ;;
        *) return 1 ;;
    esac
}

# Sets SSH_HOST and SSH_PORT for an instance, or fails.
resolve_instance() {
    local id="$1" url hostport
    url="$(instance_ssh_url "$id")" \
        || die "instance $id has no direct ssh address yet. Check: vastai show instance $id"
    hostport="${url#ssh://root@}"
    SSH_HOST="${hostport%%:*}"
    SSH_PORT="${hostport##*:}"
    [ -n "$SSH_HOST" ] && [ -n "$SSH_PORT" ] || die "could not parse the ssh url for instance $id."
}

# ssh with a hard alarm: a rented box can accept the connection and then
# stall, which a connect timeout does not bound.
remote() {
    local id="$1"; shift
    resolve_instance "$id"
    # shellcheck disable=SC2086
    ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 \
        -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
        -p "$SSH_PORT" "root@$SSH_HOST" "$@"
}

remote_rsync() {
    local id="$1"; shift
    resolve_instance "$id"
    rsync -az --timeout="$RSYNC_TIMEOUT" \
        -e "ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 -p $SSH_PORT" "$@"
}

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
# Offer choice follows what has actually worked: a reliable, verified host
# with enough disk, cheapest first within the price ceiling. Unreliable hosts
# cost far more in a recycled run than they save per hour.

pick_offer() {
    local query id
    # reliability is a float, not a flag: `reliable=true` is rejected by the
    # API as an unknown key. A flaky host costs far more in a recycled run
    # than it saves per hour.
    query="reliability>${VAST_MIN_RELIABILITY:-0.99} rentable=true verified=true"
    query="$query num_gpus>=${OPS_GPUS:-1}"
    query="$query gpu_name=$VAST_GPU_NAME"
    query="$query disk_space>=${VAST_DISK_GB:-40}"
    query="$query dph<=$VAST_MAX_DPH"
    [ -n "${VAST_OFFER_QUERY:-}" ] && query="$query ${VAST_OFFER_QUERY}"

    # shellcheck disable=SC2086
    id="$(vastai search offers $query -o 'dph+' --raw 2>/dev/null \
        | python3 -c '
import json,sys
try: offers = json.load(sys.stdin)
except Exception: sys.exit(0)
if not isinstance(offers, list) or not offers: sys.exit(0)
print(offers[0]["id"])
' || true)"
    [ -n "$id" ] || die "no offer matched. Loosen VAST_MAX_DPH, VAST_GPU_NAME or VAST_OFFER_QUERY."
    printf '%s' "$id"
}

create_instance() {
    local offer="$1" out id ok
    out="$(vastai create instance "$offer" \
        --image "$VAST_IMAGE" \
        --disk "${VAST_DISK_GB:-40}" \
        --ssh --direct \
        --raw 2>&1 || true)"
    ok="$(printf '%s' "$out" | python3 -c '
import json,sys
try: d = json.load(sys.stdin)
except Exception: print("parse"); sys.exit(0)
print("yes" if d.get("success") else "no")
' 2>/dev/null || echo parse)"
    id="$(printf '%s' "$out" | python3 -c '
import json,sys
try: d = json.load(sys.stdin)
except Exception: sys.exit(0)
print(d.get("new_contract") or "")
' 2>/dev/null || true)"
    if [ "$ok" != yes ] || [ -z "$id" ]; then
        # --yes on every destroy in this backend: without it the CLI asks
        # for confirmation and, with stdin redirected, ABORTS WITH EXIT 0,
        # so the failure is invisible and the instance keeps billing.
        [ -n "$id" ] && vastai destroy instance "$id" --yes >/dev/null 2>&1 || true
        die "the instance did not start. A create that reports failure never recovers; pick another host."
    fi
    printf '%s' "$id"
}

wait_ready() {
    local id="$1" deadline waited=0 step=15 err
    deadline="${VAST_READY_TIMEOUT:-900}"
    while [ "$waited" -lt "$deadline" ]; do
        if instance_ssh_url "$id" >/dev/null 2>&1; then
            # stderr is kept: it tells a box that is still booting from one that answered
            # and refused the key.
            if err="$(remote "$id" true 2>&1 >/dev/null)"; then
                return 0
            fi
            case "$err" in
                *"Permission denied"*)
                    # The box is up; the fault is on this side. Waiting out the deadline
                    # here once billed an hour of a healthy instance for nothing.
                    die "instance $id refused the ssh key (Permission denied). The key registered at
       the provider must be in the agent this shell uses: ssh-add it there (check
       SSH_AUTH_SOCK; a terminal may use a different agent than this shell).
       The instance is up and billing. After the key is in place, submit again onto it
       with VAST_INSTANCE=$id, or destroy it with: gpu-ops cancel $id" ;;
            esac
        fi
        sleep "$step"
        waited=$(( waited + step ))
    done
    die "instance $id never became reachable. Destroy it with: gpu-ops cancel $id"
}

# The spend cap. It polls the clock rather than sleeping once for the whole
# window, so suspending the laptop cannot stretch the deadline, and it reads
# the key at fire time so the key never lands in a process list.
arm_deadline() {
    local id="$1" hours secs file
    hours="${VAST_MAX_HOURS:-4}"
    # awk rather than bc, which is not everywhere, and it accepts a fraction.
    secs="$(awk -v h="$hours" 'BEGIN{printf "%d", h*3600}')"
    [ "$secs" -gt 0 ] 2>/dev/null || die "VAST_MAX_HOURS must be a positive number, got '$hours'."
    mkdir -p "$STATE_DIR"
    file="$STATE_DIR/deadline-$id"
    echo $(( $(date +%s) + secs )) > "$file"
    # The reaper is a child of this process, so it inherits every exported
    # value: the config layers, OPS_ROOT and OPS_ADAPTER_DIR. That is how it
    # knows OPS_WATCH_PULL and where this file is when it pulls before the
    # destroy.
    nohup bash "$ADAPTER_DIR/reaper.sh" "$id" "$file" >>"$STATE_DIR/reaper-$id.log" 2>&1 &
    echo "spend cap: instance $id is destroyed after ${hours}h. Remove $file to cancel." >&2
}

# ------------------------------------------------------------------ actions

action_submit() {
    [ -n "${OPS_REPO:-}" ] || die "OPS_REPO is not set; run this through ops.sh."
    [ -n "${OPS_PAYLOAD:-}" ] || die "OPS_PAYLOAD is not set; run this through ops.sh."
    [ -f "$PROVISION" ] || die "missing $PROVISION"

    local offer id stamp job_local vars_local
    if [ -n "${VAST_INSTANCE:-}" ]; then
        # Reuse a box this machine already rented, e.g. one that wait_ready gave up on and that
        # came up later. Its spend cap stays as it was armed when it was created.
        id="$VAST_INSTANCE"
        echo "reusing instance $id" >&2
    else
        offer="$(pick_offer)"
        echo "renting offer $offer" >&2
        id="$(create_instance "$offer")"
        echo "instance $id created" >&2
        arm_deadline "$id"
    fi
    wait_ready "$id"
    echo "instance $id reachable" >&2

    remote "$id" "mkdir -p $(quote_single "$REMOTE_CHECKOUT") $(quote_single "$REMOTE_OPS_DIR") $(quote_single "$LOG_DIR")" \
        || die "could not create the working directories on instance $id."

    build_rsync_excludes
    remote_rsync "$id" --delete ${RSYNC_EXCLUDE_ARGS[@]+"${RSYNC_EXCLUDE_ARGS[@]}"} \
        "$OPS_REPO/" "root@$SSH_HOST:$REMOTE_CHECKOUT/" \
        || die "the checkout did not sync to instance $id."

    stamp="$(date +%Y%m%d-%H%M%S)"
    job_local="$(mktemp -t opsjob)"
    vars_local="$(mktemp -t opsvars)"
    trap 'rm -f "${job_local:-}" "${vars_local:-}"' EXIT

    {
        echo "export OPS_JOB_NAME=$(quote_single "${OPS_JOB_NAME:-job}")"
        echo "export JOB_ID=$(quote_single "$id")"
        echo "export WORKDIR=$(quote_single "$REMOTE_CHECKOUT")"
        echo "export OPS_LOG_DIR=$(quote_single "${OPS_LOG_DIR:-logs}")"
        echo "export OPS_GPUS=$(quote_single "${OPS_GPUS:-1}")"
        [ -n "${OPS_PROJECT_DIR:-}" ] && echo "export OPS_PROJECT_DIR=$(quote_single "$OPS_PROJECT_DIR")"
        [ -n "${VAST_PYTHON:-}" ] && echo "export VAST_PYTHON=$(quote_single "$VAST_PYTHON")"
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

    # The runner is a wrapper, exactly as on the other backend: the payload is
    # called where it sits in the checkout, never inlined, so it still finds
    # its own repository from its own path.
    {
        echo '#!/usr/bin/env bash'
        echo "OPS_VARS_FILE=$(quote_single "$REMOTE_OPS_DIR/vars-$stamp.sh")"
        echo 'export OPS_VARS_FILE'
        cat "$PROVISION"
        printf '\nbash %s/%s\n' "$(quote_single "$REMOTE_CHECKOUT")" "$(quote_single "$OPS_PAYLOAD")"
    } > "$job_local"

    # No --chmod: macOS openrsync rejects it. Both files are created 0600
    # locally and -a carries the mode.
    remote_rsync "$id" "$job_local" "root@$SSH_HOST:$REMOTE_OPS_DIR/job-$stamp.sh" \
        || die "the job script did not sync to instance $id."
    remote_rsync "$id" "$vars_local" "root@$SSH_HOST:$REMOTE_OPS_DIR/vars-$stamp.sh" \
        || die "the job variables did not sync to instance $id."
    rm -f "$job_local" "$vars_local"
    trap - EXIT

    # Detached, so the ssh session ending does not end the run. The log name
    # carries the instance id, which is what `logs` globs for.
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
        vastai show instance "$id" 2>/dev/null || true
        echo "--- payload ---"
        remote "$id" "pgrep -af 'bash .*job-' | head -5; \
            echo '--- exit ---'; cat $(quote_single "$LOG_DIR")/*$id*.exit 2>/dev/null; true" 2>/dev/null || true
    else
        vastai show instances 2>/dev/null || true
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
    [ -n "$id" ] || die "logs needs an instance id."
    # -q suppresses tail's "==> path <==" banner, which would print the
    # resolved remote path into the terminal and from there into notes.
    if [ "$follow" -eq 1 ]; then
        resolve_instance "$id"
        exec ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 \
            -p "$SSH_PORT" "root@$SSH_HOST" \
            "tail -q -f $(quote_single "$LOG_DIR")/*$id*.out 2>/dev/null"
    fi
    remote "$id" "tail -q -n 60 $(quote_single "$LOG_DIR")/*$id*.out 2>/dev/null; \
        echo '--- exit ---'; cat $(quote_single "$LOG_DIR")/*$id*.exit 2>/dev/null; true"
}

# Which instance a pull reads. The id given with --job wins, then
# VAST_INSTANCE. With neither, the deadline files say which instances this
# machine rented and has not seen destroyed. Exactly one of them is an
# answer. None or several is a question for the person.
pull_instance() {
    local id="${1:-${VAST_INSTANCE:-}}" f found="" count=0
    if [ -z "$id" ]; then
        for f in "$STATE_DIR"/deadline-*; do
            [ -f "$f" ] || continue
            found="${f##*/deadline-}"
            count=$(( count + 1 ))
        done
        case "$count" in
            1) id="$found" ;;
            0) die "pull needs an instance and none is on record here. Write: gpu-ops pull --job <id> <path>" ;;
            *) die "pull needs an instance and $count are on record here. Write: gpu-ops pull --job <id> <path>" ;;
        esac
    fi
    # The id reaches vastai and an error message. ops.sh checks --job, but
    # VAST_INSTANCE and a file name arrive unchecked.
    case "$id" in
        [!0-9]*|*[!0-9A-Za-z_.]*) die "an instance id starts with a digit. Got '$id'." ;;
    esac
    printf '%s' "$id"
}

action_pull() {
    local rel="${1:-}" id
    [ -n "$rel" ] || die "pull needs a path relative to the checkout root."
    id="$(pull_instance "${2:-}")" || exit 1
    case "$rel" in
        /*|*..*) die "pull takes a path inside the checkout, not '$rel'." ;;
    esac
    # Into this repository's ignored state dir, never the consumer checkout:
    # logs carry host names and paths, and that checkout must not gain them.
    local dest_root dest
    dest_root="${OPS_ROOT:-$ADAPTER_DIR/../..}/.ops-state/pulled"
    dest="$dest_root/$(dirname "$rel")"
    mkdir -p "$dest"
    resolve_instance "$id"
    remote_rsync "$id" "root@$SSH_HOST:$REMOTE_CHECKOUT/$rel" "$dest/" || return 1
    echo "pulled to $dest_root/$rel"
}

action_cancel() {
    local id="${1:-}"
    [ -n "$id" ] || die "cancel needs an instance id."
    vastai destroy instance "$id" --yes >/dev/null 2>&1 \
        || die "could not destroy instance $id. Check it by hand: vastai show instances"
    # The CLI has returned success while the box kept running before, and a
    # missed destroy bills by the hour, so trust the listing, not the call.
    sleep 15
    if vastai show instance "$id" >/dev/null 2>&1; then
        die "instance $id still exists after destroy. Retry: vastai destroy instance $id --yes"
    fi
    rm -f "$STATE_DIR/deadline-$id"
    echo "instance $id destroyed"
}

action_shell() {
    local id="${1:-${VAST_INSTANCE:-}}"
    [ -n "$id" ] || die "shell needs an instance: gpu-ops shell <id>"
    resolve_instance "$id"
    exec ssh -o StrictHostKeyChecking=accept-new -p "$SSH_PORT" "root@$SSH_HOST"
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
