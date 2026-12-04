#!/usr/bin/env bash
# Node-side provisioning for a rented instance.
#
# The adapter puts this file after a line that sets OPS_VARS_FILE, then a line
# that runs the payload where it sits in the checkout. The payload runs as a
# child of this shell, so the exported variables and the virtualenv reach it,
# and this shell stays alive to write the exit sentinel afterwards.
#
# Every value arrives from the environment. This file holds no host, account
# or path of its own.
set -euo pipefail

# This job's variables, written by the adapter.
if [ -n "${OPS_VARS_FILE:-}" ] && [ -f "$OPS_VARS_FILE" ]; then
    # shellcheck disable=SC1090
    . "$OPS_VARS_FILE"
fi

: "${WORKDIR:?WORKDIR is not set}"

# The consumer's Python project. OPS_PROJECT_DIR comes from the project's
# .gpu-ops; without one the repository root is the project.
PROJECT="$WORKDIR/${OPS_PROJECT_DIR:-.}"
[ -d "$PROJECT" ] || { echo "ERROR: the synced checkout has no ${OPS_PROJECT_DIR:-.} directory; check OPS_PROJECT_DIR" >&2; exit 1; }

# ------------------------------------------------------------- sentinel
# A watcher decides liveness from this file, not from a remote process list.
# The trap fires on every exit path, so the file always appears with the
# payload's exit code in it. The write is atomic.

JOB_LOG_DIR="$WORKDIR/${OPS_LOG_DIR:-logs}"
JOB_SENTINEL="$JOB_LOG_DIR/${OPS_JOB_NAME:-job}-${JOB_ID:-none}.exit"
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

# --------------------------------------------------------------- caches
export PYTHONUNBUFFERED="${PYTHONUNBUFFERED:-1}"
export TMPDIR="${TMPDIR:-/tmp}"
export PIP_CACHE_DIR="${PIP_CACHE_DIR:-$TMPDIR/pip}"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$TMPDIR/cache}"
mkdir -p "$PIP_CACHE_DIR" "$XDG_CACHE_HOME"

# Persistent across a resubmit only if the instance survives, which is not
# assumed. Keeping it in the checkout means `pull` can bring it back.
export JAX_COMPILATION_CACHE_DIR="${JAX_COMPILATION_CACHE_DIR:-$PROJECT/.jax_cache}"
mkdir -p "$JAX_COMPILATION_CACHE_DIR"

# --------------------------------------------------------------- python
# The checkout carries its own dependency set, so install from it rather than
# from a second list that would drift. uv resolves the lock file when there is
# one, which is what keeps a pinned pair intact.

cd "$PROJECT"
# A rented image does not always ship uv, and a lock file is only honoured
# by uv: without it the fallback below is a plain pip install that ignores
# every pin. Fetch uv into the image's own python first; it is one wheel.
if ! command -v uv >/dev/null 2>&1; then
    echo "installing uv into the image's python"
    python3 -m pip install --quiet uv 2>/dev/null || pip install --quiet uv || true
    export PATH="$(python3 -c 'import sysconfig; print(sysconfig.get_path("scripts"))' 2>/dev/null):$PATH"
fi
if [ ! -d .venv ]; then
    echo "creating the job venv in the checkout"
    if command -v uv >/dev/null 2>&1; then
        uv venv --python "${VAST_PYTHON:-3.11}" .venv
    else
        python3 -m venv .venv
    fi
fi
# shellcheck disable=SC1091
. .venv/bin/activate

if command -v uv >/dev/null 2>&1 && [ -f pyproject.toml ]; then
    uv sync --frozen 2>/dev/null || uv sync
else
    pip install --quiet -e . 2>/dev/null || pip install --quiet -r requirements.txt
fi

export PYTHONPATH="$PROJECT${PYTHONPATH:+:$PYTHONPATH}"

# Say which interpreter answered without printing where it lives: this log is
# read on someone else's screen.
case "$(command -v python3)" in
    "$PROJECT/.venv"/*) echo "python: $(python3 --version), from the job venv" ;;
    *)                  echo "python: $(python3 --version), NOT from the job venv" ;;
esac

# ------------------------------------------------------------ gpu check
# Fail here rather than after minutes of setup if the box did not give us the
# devices the job was sized for. The driver's own listing, not any framework:
# the box has the driver whatever the project imports.
want_gpus="${OPS_GPUS:-1}"
have_gpus="$(nvidia-smi -L 2>/dev/null | grep -c '^GPU ' || true)"
echo "gpus: the box shows $have_gpus, job is sized for $want_gpus"
if [ "${have_gpus:-0}" -lt "$want_gpus" ]; then
    echo "ERROR: the box gave $have_gpus GPUs, the job is sized for $want_gpus" >&2
    exit 1
fi

# ------------------------------------------------- experiment tracking
# Online needs a credential and a reachable API host. Offline needs neither
# and syncs later, so it is the safe default. A value the submit carried wins.
# Every outcome prints one line that names its reason.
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
export WANDB_MODE="${WANDB_MODE:-$OPS_TRACKING_MODE}"
if [ -z "${WANDB_API_KEY:-}" ] && [ -n "${OPS_TRACKING_API_KEY:-}" ]; then
    export WANDB_API_KEY="$OPS_TRACKING_API_KEY"
fi
# Inside the checkout so `pull` recovers it; the box is disposable.
export WANDB_DIR="${WANDB_DIR:-$PROJECT/wandb}"
mkdir -p "$WANDB_DIR"

# The payload expects the repository root, not the Python project.
cd "$WORKDIR"
