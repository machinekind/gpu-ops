# gpu-ops

Private operations repository for remote GPU work. Installed once, used from
any consumer repository.

It holds the dispatcher and the backend adapters. No site value and no
project name is committed here. The job scripts it runs (payloads) live in
consumer repositories. This repository validates them, ships them and
follows them.

## Install

```bash
git clone git@github.com:machinekind/gpu-ops.git ~/git/machinekind/gpu-ops
cd ~/git/machinekind/gpu-ops
./ops.sh setup
```

`setup` asks about every value in `.env.example`, writes `.env`, and offers
to create the `gpu-ops` command. The command it creates is a symlink:

```bash
ln -s ~/git/machinekind/gpu-ops/ops.sh ~/.local/bin/gpu-ops
```

If your shell cannot find `gpu-ops` afterwards, `~/.local/bin` is not on
PATH. macOS leaves it off by default. Add it in your shell profile:

```bash
export PATH="$HOME/.local/bin:$PATH"
```

Any other directory on PATH works the same way.

The script follows the symlink back to the clone. There it finds its
adapters and its `.env`. The clone is the installation. Moving or deleting
the clone breaks the command until you link it again. To update, run
`git pull` in the clone.

To skip the wizard, run `cp .env.example .env` and fill it in yourself.

## Configuration

Two layered files hold every value.

| File | Lives | Holds |
|---|---|---|
| `.env` | next to `ops.sh`, gitignored | your machine and site: login, host, partition, storage, tracking key |
| `.gpu-ops` | at a consumer repository's root, gitignored | that project: payload directory, remote checkout name, and any per-project override of a `.env` key |

A value in `.gpu-ops` wins over `.env`. A variable set in your shell wins
over both. A key's prefix names its reader. The dispatcher reads `OPS_*`,
the slurm adapter reads `SLURM_*`, the vast adapter reads `VAST_*`, the brev
adapter reads `BREV_*`.

`gpu-ops` finds the consumer repository the way git finds `.git`: it walks
up from the working directory to the nearest `.gpu-ops` file. It therefore
works from anywhere inside a checkout. `--repo PATH` names a checkout
explicitly.

A consumer repository gitignores `.gpu-ops` and commits a
`.gpu-ops.example` with the project values filled in and the personal ones
empty. `.gpu-ops.example` in this repository is the generic template.

One project value decides whether results survive a rented machine.
`OPS_WATCH_PULL` lists where the project's results land, as paths relative
to the checkout root, separated by spaces. While `gpu-ops watch` follows a
job it pulls each path every `OPS_WATCH_PULL_INTERVAL` seconds (600 by
default), and once more when the payload ends. On the vast backend the spend
cap also pulls them one last time before it destroys the instance, for at
most `VAST_REAPER_PULL_TIMEOUT` seconds. Everything arrives under
`.ops-state/pulled/`. Left empty, nothing is pulled unless you run
`gpu-ops pull` yourself. The slurm backend ignores the setting, because its
storage outlives the job.

Three other places hold real values and are never committed. `.ops-state/`
accumulates job ids, payload names and pulled logs. Each slurm submit
places a merged copy of the config on the remote account with restricted
permissions. Each submit also leaves a job script and a variables file
under the remote `.ops` directory. The variables file holds every
`--export` value in plaintext, because the job sources it when it starts.
Submits sweep those away after `OPS_KEEP_DAYS` days (7 by default). On a
shared remote account, treat anything you pass with `--export` as readable
by the others, and rotatable. The output of `status`, `logs` and a refused
`submit` contains resolved paths and names too. If you capture any of it,
send it to `.ops-state/`. `.gitignore` covers the usual capture names, and
the state directory is the place meant to hold them.

## Verbs

| Verb | What it does |
|---|---|
| `submit` | Validates a payload locally, ships the checkout, queues the job, prints the job id. |
| `describe` | Prints a payload's declared inputs, read from the file without running it. |
| `status` | Shows the queue, or one job. |
| `logs` | Tails a job's output and error files, `--follow` to keep tailing. |
| `pull` | Copies one path back from the remote, into this repo's `.ops-state/pulled/`. On the vast backend `--job ID` names the instance. Without it, the one instance still on record here is used. |
| `cancel` | Cancels a job. |
| `shell` | Opens an interactive session on the remote host. |
| `watch` | Follows one job to completion by its sentinel file. On the vast backend it also pulls the `OPS_WATCH_PULL` paths while the job runs and when it ends. |
| `setup` | Builds `.env` interactively from `.env.example`. |

## Worked example

Queue a training run from anywhere inside a consumer checkout, then check
on it:

```bash
gpu-ops submit --name loco --gpus 4 --time 06:00:00 \
    --export EXPERIMENT=locomotion --export RUN_NAME=loco_1 -- train.sh

gpu-ops status
```

On the vast backend, keep a watch running for as long as the job does. With
`OPS_WATCH_PULL` set, the watch is what brings checkpoints home before the
instance is gone:

```bash
gpu-ops watch 12345
gpu-ops pull --job 12345 path/to/results
```

`submit` reads the payload's own declaration before anything leaves the
machine. A misspelled variable, a missing required variable, or too few
GPUs is refused here, with the declared names printed.

## Layout

```
ops.sh                      the single entry point, installed as gpu-ops
adapters/<backend>/         one directory per backend: slurm, vast, brev
lib/contract.sh             reads a payload's declaration, without running it
lib/setup.sh                the .env wizard
CONTRACT.md                 what a payload must look like
.env.example                every site value, with a placeholder and a comment
.gpu-ops.example            the per-project file, generic template
.ops-state/                 local, ignored: poll timestamps, submit log, pulls
```

Everything is bash 3.2 and avoids GNU-only flags, because the team runs
this on macOS and Linux both. Keep new code inside that subset.
