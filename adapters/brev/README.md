# brev backend

Rents one instance per job through the brev CLI (NVIDIA Brev), the way the
vast backend does through vastai. Differences that matter:

- The job id is the instance **name** (`<stamp>-<job>`), which the CLI also
  uses as the ssh alias. `brev refresh` regenerates the aliases; the adapter
  runs it when an alias is missing.
- The login lives in the CLI (`brev login`, interactive, once). No key,
  host or user is configured here.
- There is no spend cap and no reaper. `gpu-ops watch` reports the payload's
  end and, with `BREV_STOP_WHEN_DONE=1`, stops the box on types that allow
  it (feature `S` in `brev search`). `gpu-ops cancel NAME` deletes it.
  `brev ls` is the truth about what is billing.
- The instance is a bare Ubuntu VM with the driver installed. OS packages
  the payloads need go in a first-boot script named by
  `BREV_STARTUP_SCRIPT`; the job venv is built from the project's lock file
  by `provision.sh` with a uv it installs into the login user's bin.

## Usage

    gpu-ops submit --backend brev --export DATASET_ROOT=... -- sim/jobs/preflight.sh
    OPS_BACKEND=brev gpu-ops watch <name>
    gpu-ops logs --backend brev <name>
    BREV_INSTANCE=<name> gpu-ops pull --backend brev sim/runs/<run>
    gpu-ops cancel --backend brev <name>

## Keys for .env.example

The site template could not be edited by the agent that wrote this backend
(its `.env*` files are deny-listed for it). Paste this section into
`.env.example` under the vast section, and adjust the prefix sentence at the
top of that file to mention `BREV_*`.

```
# ----------------------------------------------------------- brev backend
# Instances rented through the brev CLI (NVIDIA Brev). Only read when the
# brev backend runs. The CLI holds the login (`brev login` once, interactive)
# and writes an ssh alias per instance, so no key, host or user lives here.
# Directory on the instance that holds the checkout, relative to the login
# user's home unless it starts with a slash.
BREV_WORKSPACE=work
# Exact instance types to try, in order, comma separated (`brev search gpu`
# lists them). Empty: pick from the catalog with the filters below.
BREV_TYPES=
# GPU models accepted, space separated, matched case-insensitively as
# substrings of the catalog's gpu name. Cheapest match first.
BREV_GPU_NAMES=H100 H200
# Floors on the instance: vCPUs, VRAM per GPU in GB, disk in GB. An image
# dataloader is CPU bound, so the vCPU floor matters more than the GPU.
BREV_MIN_VCPU=24
BREV_MIN_VRAM=80
BREV_MIN_DISK=200
# Ceiling on price per hour in USD. 0: none.
BREV_MAX_PRICE=6
# Only instance types that can be stopped and restarted with their disk.
# 1 to require it; 0 to allow any. Few single-GPU H100 types are stoppable.
BREV_STOPPABLE=0
# Providers accepted, space separated substrings of the catalog's cloud or
# provider column, e.g. "lambda hyperstack". Empty: any.
BREV_PROVIDER=
# How many matching types become the fallback chain of one create.
BREV_MAX_CANDIDATES=6
# Seconds to wait for a new instance to become ready and accept ssh.
BREV_READY_TIMEOUT=900
# Script run once at first boot, as root, path relative to the consumer
# checkout (or absolute). Empty: none. For OS packages the payloads need.
BREV_STARTUP_SCRIPT=
# 1 installs Jupyter on the instance (the CLI's default); 0 skips it.
BREV_JUPYTER=0
# Python for the job venv on the instance.
BREV_PYTHON=3.12
# 1 makes `gpu-ops watch` stop the instance (disk kept) once the payload has
# finished, on types that allow it. It never stops a running payload.
BREV_STOP_WHEN_DONE=0
# ssh alias suffix to prefer, e.g. -host for the VM behind a container.
BREV_SSH_SUFFIX=
# How many failed polls in a row make the watch give up.
BREV_UNREACHABLE_STREAK=5
```

## Not yet verified on a live instance

Written against the CLI's help and the catalog's JSON, before a login was
available. The first real submit should be `preflight.sh`, and these are the
assumptions it tests: `brev create` prints and returns once the box is
ready; the ssh alias is the instance name (or `NAME-host`); the login user
is unprivileged with a home directory that persists; `brev delete` takes no
confirmation on stdin; `brev ls --json` lists instances by `name` with a
`status` field.
