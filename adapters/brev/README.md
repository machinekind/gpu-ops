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

## Keys

Every `BREV_*` key has its line and its help text in `.env.example` at the
repository root, in the brev section. `gpu-ops setup` builds its questions
from there. `BREV_INSTANCE` is not a setting: it names one instance for a
single command and is set in the shell, as in the usage above.

## Not yet verified on a live instance

Written against the CLI's help and the catalog's JSON, before a login was
available. The first real submit should be `preflight.sh`, and these are the
assumptions it tests: `brev create` prints and returns once the box is
ready; the ssh alias is the instance name (or `NAME-host`); the login user
is unprivileged with a home directory that persists; `brev delete` takes no
confirmation on stdin; `brev ls --json` lists instances by `name` with a
`status` field.
