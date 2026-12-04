# gpu-ops agent guide

This repository dispatches GPU jobs to remote backends. It contains the
entry point `ops.sh`, installed as the `gpu-ops` command, and one adapter per
backend. It contains no training code, no experiment values, no site values,
and no consumer project's name: any repository with a `.gpu-ops` file at its
root is a consumer.

## The payload contract

A payload is a job script in a consumer repository. `CONTRACT.md` here is the
definition, and this repository owns it. Read it before changing `submit`.

What matters here:

- A payload declares its inputs in ordinary shell: `: "${NAME:?message}"` for
  required, `: "${NAME:=default}"` for optional, and
  `export NAME="${NAME:-default}"` when a child process must see it. Two of
  them, `GPUS` and `ON_FAILURE`, are read by the dispatcher as well.
- Nothing ships from here into a consumer repository. A payload sources no
  file of ours and calls no function of ours. It runs under plain bash with
  this repository absent.
- `lib/contract.sh` reads a declaration out of the file as text. Never execute
  a payload to find out what it is: it belongs to another repository, and
  running it would run the job on this machine.
- A payload assumes the caller has already established the Python
  environment, the GPUs, the captured output, and the exit sentinel. The
  backend's node-side preamble establishes them.
- A payload contains no scheduler, host, or transfer command. If you find one
  there, it belongs in an adapter.
- A payload contains no site value either: no host, account, partition, module
  name, or absolute path outside its own repository, in code or in a comment.
  A default must be repository-relative or a bare name.
- Domain environment (`MUJOCO_GL` and its kin) is the payload's own to
  declare. Do not add domain defaults to an adapter or a preamble; that is
  how this repository grows a dependency on one project.

`submit` refuses a job locally, before contacting anything, when an `--export`
names an undeclared variable, when a required variable has no value, or when
the request asks for fewer GPUs than the payload declares.

## Configured values

Two layered, gitignored files, same format, one parser. `.env` next to
`ops.sh` holds the site and the person: host, login, partition, storage,
tracking key. `.gpu-ops` at a consumer repository's root holds the project:
payload directory, remote checkout name, and any per-project override of a
`.env` key. `.gpu-ops` wins over `.env`; a shell variable wins over both.
The consumer repository is found by walking up from the working directory,
or from `--repo`.

Prefixes are ownership. `OPS_*` is read by the dispatcher, `SLURM_*` only by
`adapters/slurm`, `VAST_*` only by `adapters/vast`. A new key gets the prefix
of the one component that reads it; a key two adapters read is the
dispatcher's and gets `OPS_`.

Rules:

- Never write a real host, user, path, partition, or account into a tracked
  file. Not in code, not in a comment, not in a document, not in an example.
- Never read `.env` or a `.gpu-ops` to answer a question, and never quote a
  value from either. Being unable to read them says nothing about whether the
  remote side is up.
- The same rule covers this tool's own output. `status`, `logs`, `pull` and a
  refused `submit` print resolved paths, node names, account names and job
  names. Do not copy that output into a file, a commit message, an issue, a
  report or a chat. Summarise it instead.
- A new site setting means a new line in `.env.example` with a placeholder
  and a short comment; a new project setting means the same in
  `.gpu-ops.example`. `setup` builds its questions from `.env.example`, so a
  key without a comment is a question without help text.
- A public consumer repository's committed `.gpu-ops.example` carries `OPS_*`
  keys only. Backend key names (`SLURM_*`, `VAST_*`) stay out of public
  templates: they advertise where the jobs run. This repository ships the
  adapters, so its own template may name them as override examples: here
  they say what the tool supports, not where any one project runs.
- There is no automated leak guard here, on purpose. A guard needs a list of
  what it is guarding, and that list describes the thing being hidden. Keeping
  site values in the gitignored layers is the whole mechanism.
- Never add a list of banned words, obfuscated or not. Hiding a word from a
  text search does not hide it from a reader.

## Submitting is a human decision

A submit spends queue time and writes to remote storage. Do not run
`gpu-ops submit` without explicit authorisation for that specific job. The
same goes for `cancel`, which destroys running work, and for `shell`, which
opens an interactive session.

`describe`, `setup` and local validation are safe: they touch nothing remote.
`status`, `logs` and `pull` are read-only but they do connect, so they cost a
session slot and they print resolved values.

`OPS_POLL_INTERVAL` is the floor between polls, and `gpu-ops` warns when you
go under it. Respect it: the session limit is per account, so polling in a
tight loop locks out everyone using that account, not just you.

## Adapters

```
adapters/<backend>/adapter.sh       the dispatcher's backend half
adapters/<backend>/header.template  the batch header, one placeholder per sized value
adapters/<backend>/preamble.sh      what runs on the node before the payload
adapters/<backend>/watchdog.sh      liveness watch for one job, run by `gpu-ops watch`
```

`ops.sh` calls `adapter.sh ACTION [ARG...]` and passes everything in the
environment. The interface is:

| Variable | Meaning |
|---|---|
| `OPS_ROOT` | This repository's directory. |
| `OPS_BACKEND` | The selected backend name. |
| `OPS_ADAPTER_DIR` | `adapters/<backend>`. |
| `OPS_REPO` | The local consumer checkout, absolute. |
| `OPS_REPO_NAME` | The checkout's directory name on the remote side. |
| `OPS_PAYLOAD` | The payload path, relative to the checkout root. |
| `OPS_JOB_NAME`, `OPS_GPUS`, `OPS_TIME` | The resolved request. |
| `OPS_EXPORTS_FILE` | A local file, one `VAR=VALUE` per line. |
| `OPS_CONFIG_FILE` | The merged config layers, project lines first. |

Every value from the config layers is exported too. Actions are `submit`,
`status`, `logs`, `pull`, `cancel`, and `shell`. `submit` prints the job id
as its only standard output and exits non zero when the id cannot be parsed.
The other actions print text for a human.

`pull` is called as `adapter.sh pull PATH [JOB_ID]`. The job id comes from
`gpu-ops pull --job ID PATH` and is optional. A backend with one shared
checkout for every job ignores it, as slurm does. A backend with one machine
per job needs it, and the vast adapter falls back to `VAST_INSTANCE` and then
to the single deadline file in `.ops-state/`.

`gpu-ops watch` execs `watchdog.sh` with `OPS_ROOT`, `OPS_BACKEND` and
`OPS_ADAPTER_DIR` exported, so a watchdog can call its own adapter.
`OPS_WATCH_PULL` lists the paths a watch brings back and
`OPS_WATCH_PULL_INTERVAL` is the seconds between pulls. The vast watchdog
and the vast reaper both honour them by calling `adapter.sh pull`, so there
is one copy of the transfer logic and one landing place. The slurm watchdog
does not read them: that storage outlives the job, and that watchdog must
not read the shared filesystem while a job runs.

Job variables travel in a file, not on the submit line, so a value may contain
a comma. The slurm backend also ships `OPS_CONFIG_FILE` to the remote account
for the preamble to read; the vast backend ships nothing of it, because a
rented box belongs to a third party, and forwards single values instead.

## Adding a backend

1. Create `adapters/<name>/adapter.sh` and make it executable.
2. Implement the six actions. Fail with a message that says what to fix.
3. Add any new setting to `.env.example` under the backend's own prefix,
   `<NAME>_*`, with a placeholder. `setup` picks the section up by that
   prefix automatically.
4. Add whatever the backend needs on the node. It must establish everything
   the payload contract promises the payload.
5. Select it with `--backend <name>`, or make it the default with
   `OPS_BACKEND`.

The team runs this on macOS and Linux both, so everything stays inside bash
3.2 and the BSD/GNU-common flag subset: no `readlink -f`, no `sed -i` without
a suffix, no `date -d`, no `mapfile`, no associative arrays, and no rsync
`--chmod` (macOS ships openrsync, which rejects it; create a file 0600
locally and let `-a` carry the mode).

Validate a shell change with `bash -n` on every file you touched, then a
`submit` that you expect to be rejected locally. A rejected submit contacts
nothing.
