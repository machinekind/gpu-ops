# gpu-ops

Private operations repository for remote GPU work. Installed once, used from
any consumer repository.

It holds the dispatcher and the backend adapters. No site value and no
project name is committed here, and no training logic: the job scripts it
runs (payloads) live in consumer repositories, and this repository only
validates them, ships them and follows them.

## Install

```bash
git clone <this-repo> ~/git/machinekind/gpu-ops
cd ~/git/machinekind/gpu-ops && ./ops.sh setup
```

`setup` walks `.env.example` interactively, writes `.env`, and offers to link
the command into `~/.local/bin/gpu-ops`. The manual equivalent:

```bash
cp .env.example .env    # then fill in your own values
ln -s "$PWD/ops.sh" ~/.local/bin/gpu-ops
```

The `gpu-ops` command used throughout this document IS that symlink: there
is no separate binary and no install step beyond it. The script follows the
link back to the clone (`readlink` by hand, so it works on macOS too), which
is how it finds its adapters and the `.env` next to itself. Two consequences:
the clone is the installation, so moving or deleting it breaks the command
until you re-link; and updating is `git pull` in the clone, nothing else.
Any directory on PATH works in place of `~/.local/bin`; on macOS
`~/.local/bin` usually is not on PATH until you add it.

## Configuration is two layered files

| File | Lives | Holds |
|---|---|---|
| `.env` | next to `ops.sh`, gitignored | your machine and site: login, host, partition, storage, tracking key |
| `.gpu-ops` | at a consumer repository's root, gitignored | that project: payload directory, remote checkout name, and any per-project override of a `.env` key |

A value in `.gpu-ops` wins over `.env`; a variable set in your shell wins
over both. Key prefixes say who reads what: `OPS_*` is the dispatcher,
`SLURM_*` only the slurm adapter, `VAST_*` only the vast adapter.

`gpu-ops` finds the consumer repository the way git finds `.git`: it walks up
from the working directory to the nearest `.gpu-ops` file. So it works from
anywhere inside a checkout, and `--repo PATH` points at one explicitly.

A consumer repository gitignores `.gpu-ops` and commits a `.gpu-ops.example`
with the project values filled in and the personal ones empty.
`.gpu-ops.example` in this repository is the generic template.

Three other things hold real values and are not committed. `.ops-state/`
accumulates job ids, payload names and any logs you pull. Each slurm submit
places a merged copy of the config on the remote account, with restricted
permissions. Each submit also leaves a job script and a variables file under
the remote `.ops` directory; the variables file holds every `--export` value
in plaintext, because the job sources it when it starts. Submits sweep those
away after `OPS_KEEP_DAYS` (7 by default). If the remote account is shared,
treat anything you pass with `--export` as readable by the others, and
rotatable. The output of `status`, `logs` and a refused `submit` contains
resolved paths and names too. If you capture any of it, send it to
`.ops-state/` rather than the repo root; `.gitignore` covers the usual
capture names, but the ignored state directory is the place that is meant to
hold it.

## Verbs

| Verb | What it does |
|---|---|
| `submit` | Validates a payload locally, ships the checkout, queues the job, prints the job id. |
| `describe` | Prints a payload's declared inputs, read from the file without running it. |
| `status` | Shows the queue, or one job. |
| `logs` | Tails a job's output and error files, `--follow` to keep tailing. |
| `pull` | Copies one path back from the remote, into this repo's `.ops-state/pulled/`. |
| `cancel` | Cancels a job. |
| `shell` | Opens an interactive session on the remote host. |
| `watch` | Follows one job to completion by its sentinel file. |
| `setup` | Builds `.env` interactively from `.env.example`. |

## Worked example

From anywhere inside a consumer checkout, queue a training run and check on
it:

```bash
gpu-ops submit --name loco --gpus 4 --time 06:00:00 \
    --export EXPERIMENT=locomotion --export RUN_NAME=loco_1 -- train.sh

gpu-ops status
```

`submit` reads the payload's own declaration before anything leaves the
machine. A misspelled variable, a missing required variable, or too few GPUs
is refused here, with the declared names printed.

## Layout

```
ops.sh                      the single entry point, installed as gpu-ops
adapters/<backend>/         one directory per backend
lib/contract.sh             reads a payload's declaration, without running it
lib/setup.sh                the .env wizard
CONTRACT.md                 what a payload must look like
.env.example                every site value, with a placeholder and a comment
.gpu-ops.example            the per-project file, generic template
.ops-state/                 local, ignored: poll timestamps, submit log, pulls
```

Everything is bash 3.2 compatible and avoids GNU-only flags: the team runs
this on macOS and Linux both. Keep new code inside that subset.
