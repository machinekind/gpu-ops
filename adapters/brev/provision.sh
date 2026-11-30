#!/usr/bin/env bash
# Node-side provisioning for a Brev instance.
#
# The adapter puts this file after a line that sets OPS_VARS_FILE, then a line
# that runs the payload where it sits in the checkout. The payload runs as a
# child of this shell, so the exported variables and the virtualenv reach it,
# and this shell stays alive to write the exit sentinel afterwards.
#
# Every value arrives from the environment. This file holds no host, account
# or path of its own. A Brev instance is a plain Ubuntu VM with the NVIDIA
# driver installed and an unprivileged login user, which is why uv goes into
# the user's own bin and nothing here needs root.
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
#
# A bare VM has no uv and its system pip refuses to install into the system
# python (PEP 668), so uv comes from its own installer into the user's bin.
export PATH="$HOME/.local/bin:$PATH"
if ! command -v uv >/dev/null 2>&1; then
    echo "installing uv"
    curl -LsSf https://astral.sh/uv/install.sh | sh >/dev/null 2>&1 \
        || { echo "ERROR: could not install uv" >&2; exit 1; }
fi

cd "$PROJECT"
if [ ! -d .venv ]; then
    echo "creating the job venv in the checkout"
    uv venv --python "${BREV_PYTHON:-3.12}" .venv
fi
# shellcheck disable=SC1091
. .venv/bin/activate

if [ -f pyproject.toml ]; then
    uv sync --frozen 2>/dev/null || uv sync
else
    uv pip install -r requirements.txt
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
# the box has the driver whatever the project imports. The driver version is
# printed because a wheel built for a newer CUDA than the driver supports
# imports fine and only fails at the first kernel launch.
want_gpus="${OPS_GPUS:-1}"
have_gpus="$(nvidia-smi -L 2>/dev/null | grep -c '^GPU ' || true)"
echo "gpus: the box shows $have_gpus, job is sized for $want_gpus"
nvidia-smi --query-gpu=driver_version,name,memory.total --format=csv,noheader 2>/dev/null \
    | sed 's/^/gpu: driver /' || true
if [ "${have_gpus:-0}" -lt "$want_gpus" ]; then
    echo "ERROR: the box gave $have_gpus GPUs, the job is sized for $want_gpus" >&2
    exit 1
fi
echo "cpus: $(nproc --all 2>/dev/null || echo '?')"

# ------------------------------------------------- experiment tracking
# Online needs a credential and a reachable API host. Offline needs neither
# and syncs later, so it is the safe default. A value the submit carried wins.
if [ -z "${OPS_TRACKING_MODE:-}" ]; then
    tracking_http=$(curl -sm 5 -o /dev/null -w '%{http_code}' https://api.wandb.ai 2>/dev/null || true)
    if [ -n "${OPS_TRACKING_API_KEY:-}" ] && [ "${tracking_http:-000}" != "000" ]; then
        OPS_TRACKING_MODE=online
    else
        echo "tracking: no key or API host unreachable; offline mode"
        OPS_TRACKING_MODE=offline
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
