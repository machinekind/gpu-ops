#!/bin/bash
# Node-side preamble.
#
# The adapter puts this file after the rendered batch header, then a line
# that runs the payload where it sits in the checkout. The payload runs as a
# child of this shell, so the exported variables and the activated virtualenv
# reach it, and this shell stays alive to write the exit sentinel afterwards.
#
# Every configured value arrives from the environment. The submit carries the
# variables it was given; the shipped config file fills in the rest.

set -euo pipefail

# This job's variables. The adapter writes the file and passes its path on
# the submit line, so a value may contain a comma.
if [ -n "${OPS_VARS_FILE:-}" ]; then
    [ -f "$OPS_VARS_FILE" ] || { echo "ERROR: the job variables file is missing" >&2; exit 1; }
    # shellcheck disable=SC1090
    . "$OPS_VARS_FILE"
fi

# The scheduler copies the batch script to a scratch dir, so BASH_SOURCE
# does not resolve inside the checkout. Jobs are submitted from the
# checkout, so the submit dir is the default.
WORKDIR="${WORKDIR:-${SLURM_SUBMIT_DIR:-$PWD}}"
[ -n "$WORKDIR" ] || { echo "ERROR: WORKDIR is empty" >&2; exit 1; }
# SLURM_REMOTE_ROOT may be login-home-relative, so WORKDIR can arrive as a
# relative path. Everything below derives a path from it, and this script
# ends with a cd into it, after which a relative WORKDIR resolves against
# the wrong directory: the payload call and the exit sentinel both miss.
# Pin it to an absolute path once, here, before anything uses it.
WORKDIR="$(cd "$WORKDIR" 2>/dev/null && pwd)" \
    || { echo "ERROR: WORKDIR does not exist on this node" >&2; exit 1; }

# Fill in any variable the submit did not already export. Plain KEY=VALUE
# lines. A trailing comment is stripped from the value here but not by the
# reader on the other side, so never put one on a value line. An exported
# value wins, and the first occurrence of a key wins, which is how project
# lines override site lines in the merged file.
load_env_file() {
    local file="$1" line key value
    [ -f "$file" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        case "$line" in
            ''|\#*) continue ;;
            *=*) ;;
            *) continue ;;
        esac
        key="${line%%=*}"
        value="${line#*=}"
        case "$key" in
            ''|*[!A-Za-z0-9_]*) continue ;;
        esac
        case "$value" in
            *' #'*) value="${value%% #*}" ;;
            *$'\t#'*) value="${value%%$'\t'#*}" ;;
        esac
        # Strip trailing blanks left by the comment.
        while :; do
            case "$value" in
                *' '|*$'\t') value="${value%?}" ;;
                *) break ;;
            esac
        done
        [ -n "${!key:-}" ] || export "$key=$value"
    done < "$file"
}
load_env_file "${OPS_CONFIG_FILE:-}"

require_vars() {
    local var missing=0
    for var in "$@"; do
        if [ -z "${!var:-}" ]; then
            echo "ERROR: required variable $var is not set" >&2
            missing=1
        fi
    done
    [ "$missing" -eq 0 ] || exit 1
}

require_vars SLURM_PERSIST_DIR

# The consumer's Python project. OPS_PROJECT_DIR comes from the project's
# .gpu-ops; without one the repository root is the project.
PROJECT="$WORKDIR/${OPS_PROJECT_DIR:-.}"
if [ ! -d "$PROJECT" ]; then
    echo "ERROR: the synced checkout has no ${OPS_PROJECT_DIR:-.} directory; check OPS_PROJECT_DIR" >&2
    exit 1
fi

# ------------------------------------------------------------- sentinel
# A watcher decides liveness from this file, not from a remote process
# list. The trap fires on every exit path, so the file always appears
# with the payload's exit code in it. The write is atomic: a watcher
# never reads a half-written sentinel.

JOB_LOG_DIR="$WORKDIR/${OPS_LOG_DIR:-logs}"
JOB_TAG="${SLURM_JOB_NAME:-job}-${SLURM_JOB_ID:-nojob}"
JOB_SENTINEL="$JOB_LOG_DIR/$JOB_TAG.exit"
mkdir -p "$JOB_LOG_DIR"
rm -f "$JOB_SENTINEL"

write_sentinel() {
    rc=$?
    if echo "$rc" > "$JOB_SENTINEL.tmp" 2>/dev/null; then
        mv -f "$JOB_SENTINEL.tmp" "$JOB_SENTINEL" 2>/dev/null || true
    fi
    return 0
}
# TERM and INT exit through the shell so the EXIT trap still runs.
trap 'exit 143' TERM
trap 'exit 130' INT
trap write_sentinel EXIT

# ------------------------------------------------------- cache isolation
# The home directory is shared across nodes. Two jobs writing one cache
# corrupt it, so every per-job cache lives in this job's temporary dir.

# Every name here defers to a value the submit carried, which is the rule
# CONTRACT.md states for the whole set.
: "${TMPDIR:?TMPDIR is not set; this must run inside a scheduler job}"
export PYTHONUNBUFFERED="${PYTHONUNBUFFERED:-1}"
export PIP_CACHE_DIR="${PIP_CACHE_DIR:-$TMPDIR/pip}"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$TMPDIR/cache}"
mkdir -p "$PIP_CACHE_DIR" "$XDG_CACHE_HOME"

# The compile cache is persistent so a resubmit of the same model skips
# the multi-minute compile. When that directory is not writable the job
# must still run, so fall back to a warmed copy in the temporary dir.
export JAX_COMPILATION_CACHE_DIR="${JAX_COMPILATION_CACHE_DIR:-${SLURM_COMPILE_CACHE_DIR:-$SLURM_PERSIST_DIR/jax_cache}}"
if ! { mkdir -p "$JAX_COMPILATION_CACHE_DIR" \
        && touch "$JAX_COMPILATION_CACHE_DIR/.write_probe"; } 2>/dev/null; then
    persistent_cache="$JAX_COMPILATION_CACHE_DIR"
    export JAX_COMPILATION_CACHE_DIR="$TMPDIR/jax_cache"
    mkdir -p "$JAX_COMPILATION_CACHE_DIR"
    cp -r "$persistent_cache/." "$JAX_COMPILATION_CACHE_DIR/" 2>/dev/null || true
    echo "WARN: the persistent compile cache is not writable; using TMPDIR"
else
    rm -f "$JAX_COMPILATION_CACHE_DIR/.write_probe"
fi

# ---------------------------------------------------------- python setup
# The venv lives on the persistent storage because a CUDA venv is larger
# than a typical home quota, and it is per project by default: two projects
# sharing one venv rewrite each other's pins. SLURM_VENV_DIR must be your
# own: the install below writes into whatever venv it is pointed at.
#
# The dependency list belongs to the consumer repository, in one of two
# forms. OPS_REQUIREMENTS names a requirements file and pip installs it.
# Otherwise the project's pyproject.toml, with its lock file when there is
# one, is the list, and uv syncs the venv to it the way the vast
# provisioning does: the node then runs the developer's exact pins. uv
# also replaces a venv whose interpreter does not satisfy requires-python
# (the login host's python3 can be newer than the project allows), which
# a plain venv would silently run with. The sync is a no-op once the venv
# matches, so it runs on every job. The project itself is not installed;
# PYTHONPATH points at it instead, so the venv stays decoupled from the
# checkout.

VENV_DIR="${SLURM_VENV_DIR:-$SLURM_PERSIST_DIR/venv-${OPS_REPO_NAME:-default}}"

if [ -n "${SLURM_MODULE_PYTHON:-}" ] && command -v module >/dev/null 2>&1; then
    module load "$SLURM_MODULE_PYTHON" || true
fi

if [ ! -d "$VENV_DIR" ]; then
    echo "creating the job venv on persistent storage"
    mkdir -p "$(dirname "$VENV_DIR")"
    python3 -m venv "$VENV_DIR"
fi
# shellcheck disable=SC1091
source "$VENV_DIR/bin/activate"

if [ -n "${OPS_REQUIREMENTS:-}" ]; then
    [ -f "$WORKDIR/$OPS_REQUIREMENTS" ] \
        || { echo "ERROR: OPS_REQUIREMENTS names $OPS_REQUIREMENTS and the checkout has no such file" >&2; exit 1; }
    pip install --quiet -r "$WORKDIR/$OPS_REQUIREMENTS"
elif [ -f "$PROJECT/pyproject.toml" ]; then
    # uv lives outside the venv it manages, because it may replace that venv.
    TOOLS_DIR="${SLURM_TOOLS_DIR:-$SLURM_PERSIST_DIR/tools}"
    export PATH="$TOOLS_DIR/bin:$PATH"
    if ! command -v uv >/dev/null 2>&1; then
        echo "installing uv on persistent storage"
        python3 -m pip install --quiet --target "$TOOLS_DIR" uv \
            || { echo "ERROR: uv is not on the node and pip cannot fetch it; provision the venv from a host with network" >&2; exit 1; }
    fi
    # Managed interpreters go to persistent storage too, so a requires-python
    # the node cannot satisfy is downloaded once, not per job.
    export UV_PROJECT_ENVIRONMENT="$VENV_DIR"
    export UV_PYTHON_INSTALL_DIR="${UV_PYTHON_INSTALL_DIR:-$SLURM_PERSIST_DIR/uv-python}"
    echo "syncing the job venv to the project lock"
    ( cd "$PROJECT" && { uv sync --frozen --no-dev 2>/dev/null || uv sync --no-dev; } ) \
        || { echo "ERROR: uv sync failed; the venv on persistent storage does not match the checkout" >&2; exit 1; }
    # uv may have replaced the venv; activate again so PATH points at it.
    # shellcheck disable=SC1091
    source "$VENV_DIR/bin/activate"
fi

export PYTHONPATH="$PROJECT${PYTHONPATH:+:$PYTHONPATH}"
# Say which interpreter answered without printing where it lives. This log is
# tailed to an operator's terminal, and an absolute path here would put the
# storage location into notes and tickets, which is exactly what the -q on
# tail exists to prevent.
case "$(command -v python3)" in
    "$VENV_DIR"/*) echo "python: $(python3 --version), from the job venv" ;;
    *)             echo "python: $(python3 --version), NOT from the job venv" ;;
esac

# ------------------------------------------------------- gpu assertion
# Fail here rather than after minutes of setup if the allocation did not
# give us the devices the job was sized for. The driver's own listing, not
# any framework: the node has the driver whatever the project imports.

want_gpus="${OPS_GPUS:-1}"
have_gpus="$(nvidia-smi -L 2>/dev/null | grep -c '^GPU ' || true)"
echo "gpus: allocation shows $have_gpus, job is sized for $want_gpus"
if [ "${have_gpus:-0}" -lt "$want_gpus" ]; then
    echo "ERROR: the allocation gave $have_gpus GPUs, the job is sized for $want_gpus" >&2
    exit 1
fi

# ------------------------------------------------- experiment tracking
# Online needs both a credential and a reachable API host. Offline needs
# neither and syncs later, so it is the safe default. Every outcome prints
# one line that names its reason.

if [ -z "${OPS_TRACKING_MODE:-}" ]; then
    if [ -z "${OPS_TRACKING_API_KEY:-}" ]; then
        echo "tracking: offline mode, because there is no key (OPS_TRACKING_API_KEY is empty)"
        OPS_TRACKING_MODE=offline
    else
        # The API root answers a plain GET with 404, so any HTTP status
        # counts as reachable. Only 000 means no connection. curl asks first.
        # python3 asks when curl is missing or got no answer, so one broken
        # tool is not read as a dead network. A certificate complaint also
        # proves the host answered, and python3 reports it as "tls".
        tracking_http=000
        tracking_tools=""
        if command -v curl >/dev/null 2>&1; then
            tracking_tools="curl"
            tracking_http=$(curl -sm 5 -o /dev/null -w '%{http_code}' https://api.wandb.ai 2>/dev/null || true)
        fi
        if [ "${tracking_http:-000}" = "000" ] && command -v python3 >/dev/null 2>&1; then
            tracking_tools="${tracking_tools:+$tracking_tools, }python3"
            tracking_http=$(python3 -c "
import ssl, sys, urllib.error, urllib.request
try:
    print(urllib.request.urlopen(sys.argv[1], timeout=5).getcode())
except urllib.error.HTTPError as err:
    print(err.code)
except urllib.error.URLError as err:
    print('tls' if isinstance(err.reason, ssl.SSLCertVerificationError) else '000')
except Exception:
    print('000')
" https://api.wandb.ai 2>/dev/null || true)
        fi
        tracking_http="${tracking_http:-000}"
        if [ -z "$tracking_tools" ]; then
            # Nothing here can ask, and that says nothing about the network.
            # The tracking client falls back by itself when it cannot connect.
            echo "tracking: online mode; there is a key, and no probe tool (curl, python3) to check the API host with"
            OPS_TRACKING_MODE=online
        elif [ "$tracking_http" != "000" ]; then
            echo "tracking: online mode; the API host answered (asked with $tracking_tools, http=$tracking_http)"
            OPS_TRACKING_MODE=online
        else
            echo "tracking: offline mode, because the API host is unreachable (asked with $tracking_tools, http=$tracking_http)"
            OPS_TRACKING_MODE=offline
        fi
    fi
fi
# A value the submit carried wins, the same rule this file already applies to
# the config file. A payload declares these and ops.sh accepts an --export for
# them, so overwriting here would silently discard an accepted input.
export WANDB_MODE="${WANDB_MODE:-$OPS_TRACKING_MODE}"
if [ -z "${WANDB_API_KEY:-}" ] && [ -n "${OPS_TRACKING_API_KEY:-}" ]; then
    export WANDB_API_KEY="$OPS_TRACKING_API_KEY"
fi
export WANDB_DIR="${WANDB_DIR:-${OPS_TRACKING_DIR:-$SLURM_PERSIST_DIR/tracking}}"
# Same writability hazard as the compile cache. Offline run dirs are
# small, so fall back into the checkout and keep logging.
if ! { mkdir -p "$WANDB_DIR" && touch "$WANDB_DIR/.write_probe"; } 2>/dev/null; then
    # Under the log directory, which the sync always excludes, so the next
    # submit's --delete does not destroy the runs this fallback just saved.
    echo "WARN: the tracking dir is not writable; falling back into the checkout"
    export WANDB_DIR="$JOB_LOG_DIR/tracking-fallback"
    mkdir -p "$WANDB_DIR"
else
    rm -f "$WANDB_DIR/.write_probe"
fi

# ------------------------------------------------------------- handover
# The payload tags its output with this. A submit that carried its own JOB_ID
# keeps it.
export JOB_ID="${JOB_ID:-${SLURM_JOB_ID:-none}}"

# The wrapper calls the payload by its path in the checkout, so the payload
# finds its own repository. This is only a sane starting directory.
cd "$WORKDIR"
