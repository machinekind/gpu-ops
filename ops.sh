#!/usr/bin/env bash
# Single entry point for remote GPU work. Installed as `gpu-ops`.
#
# It validates a job locally, then hands it to a backend adapter. Values come
# from two layered files: .gpu-ops in the consumer repository (per project,
# per person) and .env next to this script (per machine). Both are
# gitignored. A value in .gpu-ops wins over .env; a variable already set in
# the shell wins over both.
set -euo pipefail

# The script is reached through a symlink when installed, so BASH_SOURCE
# points at the symlink, not the repository. Follow the chain by hand:
# readlink -f is GNU and this runs on macOS too.
resolve_self() {
    local src="${BASH_SOURCE[0]}" dir
    while [ -h "$src" ]; do
        dir="$(cd "$(dirname "$src")" && pwd)"
        src="$(readlink "$src")"
        case "$src" in
            /*) ;;
            *) src="$dir/$src" ;;
        esac
    done
    cd "$(dirname "$src")" && pwd
}

OPS_ROOT="$(resolve_self)"
OPS_STATE_DIR="$OPS_ROOT/.ops-state"
PROJECT_FILE=".gpu-ops"

# ------------------------------------------------------------------ output

die() {
    echo "ERROR: $*" >&2
    exit 1
}

warn() {
    echo "WARN: $*" >&2
}

usage() {
    cat >&2 <<'EOF'
gpu-ops - submit and follow GPU jobs on a remote scheduler.

  gpu-ops submit [--backend NAME] [--name N] [--gpus N] [--time T]
                 [--repo PATH] [--export VAR=VALUE ...] -- PAYLOAD
  gpu-ops status [--backend NAME] [JOB]
  gpu-ops logs   [--backend NAME] JOB [--follow]
  gpu-ops pull   [--backend NAME] [--job JOB] RELATIVE_PATH
  gpu-ops cancel [--backend NAME] JOB
  gpu-ops shell  [--backend NAME]
  gpu-ops describe PAYLOAD
  gpu-ops watch  [--backend NAME] JOB [log-tail-lines]
  gpu-ops setup  [--force]

PAYLOAD is a payload script in the consumer repository. Give it as a path
relative to the repository root, or as a bare name inside the payload
directory. The payload declares its own inputs in plain shell; gpu-ops reads
that declaration out of the file, without running it, and checks every
--export against it before anything leaves this machine. 'describe' prints it.

'pull' copies one path back from the remote checkout. On a backend where
every job has its own machine, --job says which one. Without it the backend
uses the one job this machine still has on record, when there is exactly one.
'watch' also pulls every path listed in OPS_WATCH_PULL while the job runs,
and once more when it ends.

The consumer repository is found from the working directory: run gpu-ops
from anywhere inside a checkout that holds a .gpu-ops file, or point at one
with --repo. Values load in layers: the shell environment wins over
.gpu-ops, which wins over .env next to this script. 'setup' builds .env
interactively.
EOF
}

# ---------------------------------------------------------------- env file
# Reads plain KEY=VALUE lines. A variable already set in the environment
# wins, so a caller can override any single value for one command, and a
# file loaded earlier wins over one loaded later.

load_env_file() {
    local file="$1" line key val cur
    [ -f "$file" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        case "$line" in
            ''|'#'*) continue ;;
            *=*) ;;
            *) continue ;;
        esac
        key="${line%%=*}"
        val="${line#*=}"
        case "$key" in
            *[!A-Za-z0-9_]*) continue ;;
        esac
        eval "cur=\${$key:-}"
        [ -n "$cur" ] && continue
        case "$val" in
            '"'*'"') val="${val#\"}"; val="${val%\"}" ;;
            "'"*"'") val="${val#\'}"; val="${val%\'}" ;;
        esac
        export "$key=$val"
    done < "$file"
}

require_env() {
    local var value missing
    missing=""
    for var in "$@"; do
        eval "value=\${$var:-}"
        [ -n "$value" ] || missing="$missing $var"
    done
    if [ -n "$missing" ]; then
        echo "ERROR: missing value(s):$missing" >&2
        echo "       Set them in $PROJECT_FILE (project) or .env (site)." >&2
        echo "       .env.example and .gpu-ops.example list every value and what it means." >&2
        exit 1
    fi
}

# --------------------------------------------------------------- project
# The consumer repository is wherever a .gpu-ops file sits. Found the way
# git finds .git: from the working directory upward. --repo overrides the
# search, so any verb works from anywhere.

find_project_root() {
    local dir="$PWD"
    while :; do
        if [ -f "$dir/$PROJECT_FILE" ]; then
            echo "$dir"
            return 0
        fi
        [ "$dir" = "/" ] && return 1
        dir="$(dirname "$dir")"
    done
}

require_project() {
    if [ -z "${OPS_PROJECT_ROOT:-}" ]; then
        echo "ERROR: no consumer repository." >&2
        echo "       Run gpu-ops from inside a checkout that holds a $PROJECT_FILE file," >&2
        echo "       or point at one with --repo PATH." >&2
        exit 1
    fi
}

# --------------------------------------------------------------- backends

adapter_path() {
    echo "$OPS_ROOT/adapters/$1/adapter.sh"
}

check_backend() {
    local name="$1" path
    if [ -z "$name" ]; then
        die "no backend selected. Pass --backend NAME or set OPS_BACKEND in $PROJECT_FILE or .env."
    fi
    path="$(adapter_path "$name")"
    if [ ! -f "$path" ]; then
        echo "ERROR: unknown backend '$name'." >&2
        echo "       Available: $(list_backends)" >&2
        echo "       A backend is a directory under adapters/ holding adapter.sh." >&2
        exit 1
    fi
}

list_backends() {
    local d out
    out=""
    for d in "$OPS_ROOT"/adapters/*/; do
        [ -f "$d/adapter.sh" ] || continue
        d="${d%/}"
        out="$out ${d##*/}"
    done
    [ -n "$out" ] && echo "${out# }" || echo "(none)"
}

run_adapter() {
    local backend="$1"
    shift
    OPS_BACKEND="$backend"
    OPS_ADAPTER_DIR="$OPS_ROOT/adapters/$backend"
    export OPS_ROOT OPS_BACKEND OPS_ADAPTER_DIR
    bash "$(adapter_path "$backend")" "$@"
}

# ------------------------------------------------------------- poll budget
# The login host limits concurrent sessions per user, and that budget is
# shared by everyone working from this account. Polling faster
# than OPS_POLL_INTERVAL is how a lockout starts.

poll_guard() {
    local now last delta interval file
    interval="${OPS_POLL_INTERVAL:-0}"
    case "$interval" in ''|*[!0-9]*) return 0 ;; esac
    [ "$interval" -gt 0 ] || return 0
    file="$OPS_STATE_DIR/last-poll"
    now="$(date +%s)"
    if [ -f "$file" ]; then
        last="$(cat "$file" 2>/dev/null || echo 0)"
        case "$last" in ''|*[!0-9]*) last=0 ;; esac
        delta=$(( now - last ))
        if [ "$delta" -lt "$interval" ]; then
            warn "last poll was ${delta}s ago, budget is ${interval}s. Wait $(( interval - delta ))s before the next one."
        fi
    fi
    mkdir -p "$OPS_STATE_DIR"
    echo "$now" > "$file"
}

# ------------------------------------------------------- payload contract

# read_declaration and print_declaration parse the payload as text. See
# CONTRACT.md. A payload is a script from another repository, so it is never
# executed here to find out what it is.
# shellcheck source=lib/contract.sh
. "$OPS_ROOT/lib/contract.sh"

# A payload need not declare GPUS or ON_FAILURE. These stand in when it does
# not. Read at call time, because the config layers load after this file is
# parsed.
PARTIAL_WHEN_UNDECLARED="unspecified, assume the first failure ends the job"
gpus_when_undeclared() { echo "${OPS_DEFAULT_GPUS:-1}"; }

# A payload with no declaration block parses to nothing. Refuse it rather than
# submit something whose inputs are unknown.
require_declaration() {
    local payload_rel="$1"
    [ "$DECL_COUNT" -gt 0 ] && return 0
    echo "ERROR: $payload_rel declares no parameters." >&2
    echo "       Either it is not a payload, or its declaration block is missing." >&2
    echo "       See CONTRACT.md for the two declaration forms." >&2
    exit 2
}

# A job id reaches a remote shell, and `logs` has to leave it unquoted so it
# can glob-expand inside the log file name. So it is checked here, at the
# edge, rather than quoted later: anything but digits with an optional array
# element and step suffix is refused.
require_job_id() {
    local job="${1:-}"
    # Must start with a digit and hold nothing but digits, letters, _ . and -
    # That admits 12345, 12345_7, 12345.batch and 20260101120000-train (the
    # brev backend names instances that way), and admits no character a
    # shell would act on: no space, quote, semicolon, dollar or star. The
    # leading digit keeps a dash from ever reading as an option.
    case "$job" in
        ''|[!0-9]*|*[!0-9A-Za-z_.-]*)
            die "a job id starts with a digit, e.g. 12345, 12345_7, 12345.batch. Got '$job'."
            ;;
    esac
}

declared_kind() {
    local want="$1" i=0
    while [ "$i" -lt "$DECL_COUNT" ]; do
        if [ "${DECL_NAMES[$i]}" = "$want" ]; then
            echo "${DECL_KINDS[$i]}"
            return 0
        fi
        i=$(( i + 1 ))
    done
    return 1
}

declared_names() {
    local i=0 out=""
    while [ "$i" -lt "$DECL_COUNT" ]; do
        out="$out ${DECL_NAMES[$i]}"
        i=$(( i + 1 ))
    done
    echo "${out# }"
}

# -------------------------------------------------------- payload lookup
# A payload is given as a path relative to the repository root, or as a bare
# name inside the payload directory. OPS_PAYLOAD_DIR comes from .gpu-ops:
# where payloads live is a fact about the consumer repository.

resolve_payload() {
    local repo="$1" payload_arg="$2" payload_dir
    payload_dir="${OPS_PAYLOAD_DIR:-.}"
    RESOLVED_PAYLOAD=""
    case "$payload_arg" in
        /*)
            [ -f "$payload_arg" ] && RESOLVED_PAYLOAD="$payload_arg"
            ;;
        *)
            if [ -f "$repo/$payload_arg" ]; then
                RESOLVED_PAYLOAD="$repo/$payload_arg"
            elif [ -f "$repo/$payload_dir/$payload_arg" ]; then
                RESOLVED_PAYLOAD="$repo/$payload_dir/$payload_arg"
            elif [ -f "$repo/$payload_dir/$payload_arg.sh" ]; then
                RESOLVED_PAYLOAD="$repo/$payload_dir/$payload_arg.sh"
            fi
            ;;
    esac
    if [ -z "$RESOLVED_PAYLOAD" ]; then
        echo "ERROR: payload '$payload_arg' not found in the consumer repository." >&2
        echo "       Looked for it at the repository root and under $payload_dir/." >&2
        echo "       Available payloads:$(ls "$repo/$payload_dir" 2>/dev/null | sed 's/^/ /' | tr -d '\n')" >&2
        return 2
    fi
}

# ------------------------------------------------------------------ submit

cmd_submit() {
    local backend="" job_name="" gpus="" time_limit=""
    local payload_arg="" have_sep=0
    local export_names=() export_values=() export_from=()
    local arg pair name value

    while [ $# -gt 0 ]; do
        arg="$1"
        case "$arg" in
            --backend) [ $# -ge 2 ] || die "--backend needs a name"; backend="$2"; shift 2 ;;
            --name)    [ $# -ge 2 ] || die "--name needs a value";   job_name="$2"; shift 2 ;;
            --gpus)    [ $# -ge 2 ] || die "--gpus needs a number";  gpus="$2"; shift 2 ;;
            --time)    [ $# -ge 2 ] || die "--time needs a value";   time_limit="$2"; shift 2 ;;
            # Applied in main(), before the config layers loaded. Consumed
            # here so the option is accepted anywhere on the line.
            --repo)    [ $# -ge 2 ] || die "--repo needs a path";    shift 2 ;;
            --export)
                [ $# -ge 2 ] || die "--export needs VAR=VALUE"
                pair="$2"
                case "$pair" in
                    *=*) ;;
                    *) die "--export $pair is not VAR=VALUE. Write --export NAME=value." ;;
                esac
                name="${pair%%=*}"
                value="${pair#*=}"
                case "$name" in
                    ''|*[!A-Za-z0-9_]*) die "--export $pair has an invalid variable name '$name'." ;;
                esac
                export_names[${#export_names[@]}]="$name"
                export_values[${#export_values[@]}]="$value"
                export_from[${#export_from[@]}]="flag"
                shift 2
                ;;
            --)
                have_sep=1
                shift
                payload_arg="${1:-}"
                [ -n "$payload_arg" ] || die "no payload after --. Write: gpu-ops submit ... -- train.sh"
                shift
                [ $# -eq 0 ] || die "unexpected arguments after the payload: $*"
                break
                ;;
            -*) die "unknown option $arg. Run gpu-ops with no arguments for usage." ;;
            *)  die "the payload must come last, after --. Write: gpu-ops submit ... -- $arg" ;;
        esac
    done

    [ "$have_sep" -eq 1 ] || die "missing -- before the payload. Write: gpu-ops submit ... -- train.sh"

    backend="${backend:-${OPS_BACKEND:-}}"
    check_backend "$backend"

    require_project
    local repo="$OPS_PROJECT_ROOT"

    local payload_abs payload_rel
    resolve_payload "$repo" "$payload_arg" || exit 2
    payload_abs="$RESOLVED_PAYLOAD"
    payload_abs="$(cd "$(dirname "$payload_abs")" && pwd)/$(basename "$payload_abs")"
    case "$payload_abs" in
        "$repo"/*) payload_rel="${payload_abs#$repo/}" ;;
        *) die "the payload is outside the consumer repository. A payload must live in the checkout that gets synced." ;;
    esac

    # --- read what the payload needs, out of the file, without running it
    read_declaration "$payload_abs" || exit 2
    require_declaration "$payload_rel"

    # Problems are collected, not printed as they are found, so the plan and
    # the complaints about it appear in a fixed order.
    local errors=0 problems="" i j found kind envval

    # --- every --export must be declared
    i=0
    while [ "$i" -lt "${#export_names[@]}" ]; do
        name="${export_names[$i]}"
        if ! declared_kind "$name" >/dev/null; then
            problems="${problems}ERROR: --export $name is not declared by $payload_rel.
       Declared: $(declared_names)
       Fix the spelling, or add a param line to the payload.
"
            errors=$(( errors + 1 ))
        fi
        i=$(( i + 1 ))
    done

    # --- every required parameter must be supplied or already in the environment
    j=0
    while [ "$j" -lt "$DECL_COUNT" ]; do
        if [ "${DECL_KINDS[$j]}" = "required" ]; then
            name="${DECL_NAMES[$j]}"
            found=0
            i=0
            while [ "$i" -lt "${#export_names[@]}" ]; do
                [ "${export_names[$i]}" = "$name" ] && found=1
                i=$(( i + 1 ))
            done
            if [ "$found" -eq 0 ]; then
                eval "envval=\${$name:-}"
                if [ -n "$envval" ]; then
                    export_names[${#export_names[@]}]="$name"
                    export_values[${#export_values[@]}]="$envval"
                    export_from[${#export_from[@]}]="env"
                else
                    problems="${problems}ERROR: $payload_rel requires $name and nothing supplies it.
       Add --export $name=VALUE, or set $name in $PROJECT_FILE or .env.
"
                    errors=$(( errors + 1 ))
                fi
            fi
        fi
        j=$(( j + 1 ))
    done

    # --- the request must cover the payload's GPU count
    # A payload that declares GPUS sets the default itself, so a one-GPU job
    # does not reserve a whole node. These defaults cover a payload that
    # declares neither.
    local decl_gpus="${DECL_GPUS:-$(gpus_when_undeclared)}"
    local decl_partial="${DECL_PARTIAL:-$PARTIAL_WHEN_UNDECLARED}"
    gpus="${gpus:-$decl_gpus}"
    case "$gpus" in
        ''|*[!0-9]*) die "--gpus must be a whole number, got '$gpus'." ;;
    esac
    if [ "$gpus" -lt "$decl_gpus" ]; then
        problems="${problems}ERROR: $payload_rel declares GPUS=$decl_gpus but this submit asks for $gpus.
       Raise --gpus to at least $decl_gpus, or lower the payload's GPUS default.
"
        errors=$(( errors + 1 ))
    fi

    time_limit="${time_limit:-${OPS_TIME_LIMIT:-}}"
    [ -n "$time_limit" ] || die "no time limit. Pass --time or set OPS_TIME_LIMIT in $PROJECT_FILE or .env."
    if [ -z "$job_name" ]; then
        job_name="${OPS_JOB_NAME:-}"
        if [ -z "$job_name" ]; then
            job_name="$(basename "$payload_rel")"
            job_name="${job_name%.sh}"
        fi
    fi

    # --- what this would submit
    echo "submit plan"
    echo "  backend        $backend"
    echo "  repository     ${OPS_REPO_NAME:-$(basename "$repo")}"
    echo "  payload        $payload_rel"
    echo "  job name       $job_name"
    if [ -n "$DECL_GPUS" ]; then
        echo "  gpus           $gpus (payload declares $DECL_GPUS)"
    else
        echo "  gpus           $gpus (payload declares none; default $decl_gpus)"
    fi
    echo "  time limit     $time_limit"
    echo "  on failure     $decl_partial"
    if [ "${#export_names[@]}" -eq 0 ]; then
        echo "  variables      (none)"
    else
        i=0
        while [ "$i" -lt "${#export_names[@]}" ]; do
            name="${export_names[$i]}"
            value="${export_values[$i]}"
            case "$name" in
                *KEY*|*TOKEN*|*SECRET*|*PASSW*|*PWD*|*CRED*|*AUTH*|*SIGN*|*COOKIE*|*SESSION*) value="(hidden)" ;;
            esac
            if [ "$i" -eq 0 ]; then
                printf '  variables      %s=%s' "$name" "$value"
            else
                printf '                 %s=%s' "$name" "$value"
            fi
            [ "${export_from[$i]}" = "env" ] && printf ' (from config)'
            printf '\n'
            i=$(( i + 1 ))
        done
    fi

    if [ "$errors" -gt 0 ]; then
        echo ""
        printf '%s' "$problems" >&2
        echo "$errors problem(s). Nothing was sent anywhere." >&2
        exit 2
    fi

    # --- hand off to the backend
    local exports_file config_file
    mkdir -p "$OPS_STATE_DIR"
    exports_file="$OPS_STATE_DIR/exports.$$"
    config_file="$OPS_STATE_DIR/config.$$"
    # An --export may carry a credential. Set the umask before the files
    # exist: creating one first and restricting it after leaves a window in
    # which it is world readable.
    ( umask 077; : > "$exports_file"; : > "$config_file" )
    # Removed on every exit path, not only the successful one: an interrupt
    # during the checkout sync would otherwise leave the values on disk.
    # The names are local to this function, and the EXIT trap fires at top
    # level where they no longer exist. Without the :- form, set -u makes
    # every successful submit exit 1 after the job is already queued.
    trap 'rm -f "${exports_file:-}" "${config_file:-}"' EXIT INT TERM
    i=0
    while [ "$i" -lt "${#export_names[@]}" ]; do
        value="${export_values[$i]}"
        case "$value" in
            *'
'*) die "the value of ${export_names[$i]} contains a newline. A job variable is one line." ;;
        esac
        echo "${export_names[$i]}=$value" >> "$exports_file"
        i=$(( i + 1 ))
    done

    # The merged config the node-side reads for any value the submit did not
    # carry. Project lines first: the reader takes the first occurrence of a
    # key, which is the same precedence the local layers use.
    [ -f "$repo/$PROJECT_FILE" ] && cat "$repo/$PROJECT_FILE" >> "$config_file"
    [ -f "$OPS_ROOT/.env" ] && cat "$OPS_ROOT/.env" >> "$config_file"

    OPS_REPO="$repo"
    OPS_PAYLOAD="$payload_rel"
    OPS_JOB_NAME="$job_name"
    OPS_GPUS="$gpus"
    OPS_TIME="$time_limit"
    OPS_EXPORTS_FILE="$exports_file"
    OPS_CONFIG_FILE="$config_file"
    export OPS_REPO OPS_PAYLOAD OPS_JOB_NAME OPS_GPUS OPS_TIME OPS_EXPORTS_FILE OPS_CONFIG_FILE

    local job_id rc
    set +e
    job_id="$(run_adapter "$backend" submit)"
    rc=$?
    set -e
    rm -f "$exports_file" "$config_file"
    trap - EXIT INT TERM
    [ "$rc" -eq 0 ] || exit "$rc"
    [ -n "$job_id" ] || die "the backend returned no job id. Treat the job as not submitted and check the backend output above."
    # The adapter's contract is a job id as its ONLY standard output. Enforce
    # it here: stray text recorded as an id poisons the submissions log and
    # every later verb that interpolates the id into a remote command.
    case "$job_id" in
        [!0-9]*|*[!0-9A-Za-z_.]*)
            printf '%s\n' "$job_id" >&2
            die "the backend printed the text above where a job id belongs. The job may have been queued anyway; check gpu-ops status before resubmitting."
            ;;
    esac

    record_submit "$backend" "$job_id" "$payload_rel" "$job_name" "$gpus" "$time_limit" \
        export_names export_values
    echo "$job_id"
}

record_submit() {
    local backend="$1" job_id="$2" payload="$3" job_name="$4" gpus="$5" time_limit="$6"
    local names_ref="$7" values_ref="$8"
    local i=0 count name value line
    eval "count=\${#$names_ref[@]}"
    line=""
    while [ "$i" -lt "$count" ]; do
        eval "name=\${$names_ref[$i]}"
        eval "value=\${$values_ref[$i]}"
        case "$name" in
            *KEY*|*TOKEN*|*SECRET*|*PASSW*|*PWD*|*CRED*|*AUTH*|*SIGN*|*COOKIE*|*SESSION*) value="(hidden)" ;;
        esac
        line="$line $name=$value"
        i=$(( i + 1 ))
    done
    mkdir -p "$OPS_STATE_DIR"
    echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') backend=$backend job=$job_id repo=${OPS_REPO_NAME:-unknown} payload=$payload name=$job_name gpus=$gpus time=$time_limit vars:$line" \
        >> "$OPS_STATE_DIR/submissions.log"
}

# --------------------------------------------------------- passive verbs

cmd_passthrough() {
    local action="$1"
    shift
    local backend="" job="" args=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --backend) [ $# -ge 2 ] || die "--backend needs a name"; backend="$2"; shift 2 ;;
            --repo)    [ $# -ge 2 ] || die "--repo needs a path"; shift 2 ;;
            # Only pull takes its job as an option. Its one plain argument is
            # the path, and a path can look like anything, so the job cannot
            # be a second plain argument the way it is for the other verbs.
            --job)
                [ "$action" = pull ] || die "--job belongs to pull. Write: gpu-ops $action JOB"
                [ $# -ge 2 ] || die "--job needs a job id"
                job="$2"; shift 2 ;;
            *) args[${#args[@]}]="$1"; shift ;;
        esac
    done
    backend="${backend:-${OPS_BACKEND:-}}"
    check_backend "$backend"

    case "$action" in
        logs)
            [ "${#args[@]}" -ge 1 ] || die "logs needs a job id. Write: gpu-ops logs 12345"
            require_job_id "${args[0]}"
            poll_guard
            ;;
        pull)
            [ "${#args[@]}" -eq 1 ] || die "pull needs exactly one path, relative to the repository root."
            require_project
            OPS_REPO="$OPS_PROJECT_ROOT"
            export OPS_REPO
            # The adapter gets the job as a second argument, after the path.
            # A backend with one shared checkout for every job ignores it.
            if [ -n "$job" ]; then
                require_job_id "$job"
                args[1]="$job"
            fi
            ;;
        cancel)
            [ "${#args[@]}" -eq 1 ] || die "cancel needs exactly one job id."
            require_job_id "${args[0]}"
            ;;
        status)
            [ "${#args[@]}" -eq 0 ] || require_job_id "${args[0]}"
            poll_guard
            ;;
    esac

    run_adapter "$backend" "$action" ${args[@]+"${args[@]}"}
}

# ------------------------------------------------------------------- watch
# The watchdog needs the configured values in its own environment, and only
# this script loads them. Without a verb the operator would export a real
# host and login by hand, which is the one thing this repository exists to
# avoid.

cmd_watch() {
    local backend="" script args=()
    # Options are taken out here, the way the other verbs do it. The watchdog
    # reads its first argument as the job id, so an option that reached it
    # would end the watch in its first second.
    while [ $# -gt 0 ]; do
        case "$1" in
            --backend) [ $# -ge 2 ] || die "--backend needs a name"; backend="$2"; shift 2 ;;
            --repo)    [ $# -ge 2 ] || die "--repo needs a path"; shift 2 ;;
            -*) die "unknown option $1. Write: gpu-ops watch [--backend NAME] JOB [log-tail-lines]" ;;
            *) args[${#args[@]}]="$1"; shift ;;
        esac
    done
    [ "${#args[@]}" -ge 1 ] || die "usage: gpu-ops watch [--backend NAME] JOB [log-tail-lines]"
    [ "${#args[@]}" -le 2 ] || die "watch takes a job id and a line count, got also '${args[2]}'."
    require_job_id "${args[0]}"
    # The line count reaches a remote command too.
    if [ "${#args[@]}" -eq 2 ]; then
        case "${args[1]}" in
            ''|*[!0-9]*) die "log-tail-lines must be a whole number, got '${args[1]}'." ;;
        esac
    fi
    backend="${backend:-${OPS_BACKEND:-}}"
    check_backend "$backend"
    script="$OPS_ROOT/adapters/$backend/watchdog.sh"
    [ -f "$script" ] || die "backend '$backend' has no watchdog.sh."
    # A watchdog may call its own adapter, to pull results while the job
    # runs. Give it the same three values every adapter call gets.
    OPS_BACKEND="$backend"
    OPS_ADAPTER_DIR="$OPS_ROOT/adapters/$backend"
    export OPS_ROOT OPS_BACKEND OPS_ADAPTER_DIR
    exec bash "$script" "${args[@]}"
}

# ---------------------------------------------------------------- describe
# Reading a payload is the dispatcher's job, not the payload's. Nothing is
# executed: the declaration is parsed out of the file.

cmd_describe() {
    local payload_arg="" payload_rel
    while [ $# -gt 0 ]; do
        case "$1" in
            --repo) [ $# -ge 2 ] || die "--repo needs a path"; shift 2 ;;
            *) [ -z "$payload_arg" ] || die "describe takes one payload, got also '$1'."; payload_arg="$1"; shift ;;
        esac
    done
    [ -n "$payload_arg" ] || die "usage: gpu-ops describe PAYLOAD"
    require_project
    resolve_payload "$OPS_PROJECT_ROOT" "$payload_arg" || exit 2
    payload_rel="${RESOLVED_PAYLOAD#$OPS_PROJECT_ROOT/}"
    read_declaration "$RESOLVED_PAYLOAD" || exit 2
    require_declaration "$payload_rel"
    echo "payload=$payload_rel"
    print_declaration
}

# -------------------------------------------------------------------- main

main() {
    if [ $# -eq 0 ]; then
        usage
        exit 1
    fi

    local verb="$1"
    shift

    case "$verb" in
        -h|--help|help)
            usage
            exit 1
            ;;
        setup)
            # shellcheck source=lib/setup.sh
            . "$OPS_ROOT/lib/setup.sh"
            run_setup "$@"
            exit $?
            ;;
    esac

    # --repo has to be known before the layers load, because it decides
    # which .gpu-ops loads. A light scan; each verb still consumes the
    # option itself.
    local prev="" a repo_flag=""
    for a in "$@"; do
        [ "$prev" = "--repo" ] && repo_flag="$a"
        prev="$a"
        [ "$a" = "--" ] && break
    done

    if [ -n "$repo_flag" ]; then
        [ -d "$repo_flag" ] || die "the repository '$repo_flag' is not a directory. Fix --repo."
        OPS_PROJECT_ROOT="$(cd "$repo_flag" && pwd)"
    else
        OPS_PROJECT_ROOT="$(find_project_root || true)"
    fi
    export OPS_PROJECT_ROOT

    # The layers. A value set in the shell survives both loads; a .gpu-ops
    # value survives the .env load.
    [ -n "$OPS_PROJECT_ROOT" ] && load_env_file "$OPS_PROJECT_ROOT/$PROJECT_FILE"
    load_env_file "$OPS_ROOT/.env"

    if [ -z "$OPS_PROJECT_ROOT" ] && [ ! -f "$OPS_ROOT/.env" ]; then
        warn "no $PROJECT_FILE found from here and no .env next to gpu-ops. Run 'gpu-ops setup' to build one."
    fi

    # The remote checkout directory carries the repository's name unless the
    # project says otherwise.
    if [ -n "$OPS_PROJECT_ROOT" ] && [ -z "${OPS_REPO_NAME:-}" ]; then
        OPS_REPO_NAME="$(basename "$OPS_PROJECT_ROOT")"
    fi
    export OPS_REPO_NAME

    case "$verb" in
        submit) cmd_submit "$@" ;;
        describe) cmd_describe "$@" ;;
        watch)  cmd_watch "$@" ;;
        status|logs|pull|cancel|shell) cmd_passthrough "$verb" "$@" ;;
        *)
            echo "ERROR: unknown verb '$verb'." >&2
            usage
            exit 1
            ;;
    esac
}

main "$@"
