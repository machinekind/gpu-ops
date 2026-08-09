# Payload contract

A payload is a job script in a consumer repository. It holds domain logic only.
This document is the whole interface between a payload and `gpu-ops`.

Nothing ships from here into a consumer repository. A payload sources no file
from this repository and calls no function defined here. It is plain bash and
runs on any machine that has the consumer repository and its dependencies,
whether or not `gpu-ops` exists there.

The consumer repository carries one other thing: a `.gpu-ops` file at its
root, gitignored, personal, in plain KEY=VALUE lines. It is the dispatcher's
configuration, not the payload's: a payload never reads it and works when it
is absent. `.gpu-ops.example` next to `ops.sh` lists its keys.

## Declaring parameters

A payload reads its inputs from environment variables. It declares them with
three ordinary shell forms, before it does any work. The parser reads them
wherever they appear in the file, but put them together at the top: a
declaration below the first real step means a run can get part way in before
it discovers a missing input.

```bash
: "${CKPTS_LIST:?space-separated run names under runs/}"           # required
: "${BACKEND:=auto}"                                               # optional
export MUJOCO_GL="${MUJOCO_GL:-disabled}"                          # optional, exported
```

The forms carry their own behaviour. `:?` prints the message and exits non
zero when the variable is unset or empty. `:=` assigns the default. `export
VAR="${VAR:-default}"` does the same for a variable a child process must see.
Empty counts as unset in all three, so a caller cannot pass a blank value and
skip a required parameter.

The declaration is the code that applies it. There is no second copy to drift.

Domain environment a compute node needs, like the `MUJOCO_GL` above, is the
payload's own to declare. The dispatcher does not know the domain and sets no
such variable for you.

## Two parameters the dispatcher also reads

`GPUS` and `ON_FAILURE` are declared the same way as everything else. There is
no second syntax and no comment convention.

```bash
: "${GPUS:=4}"
: "${ON_FAILURE:=continues past a crashed checkpoint}"
```

`GPUS` is how many GPUs the payload needs. `ON_FAILURE` is one sentence on
what it does when a step fails. Both reach the payload's environment like any
other input.

One asymmetry to know: `gpu-ops` sizes the request from the payload's declared
`GPUS`, read out of the file, so `--export GPUS=2` changes what the payload
sees but not how many GPUs are asked for. Use `--gpus` for the request.

Both are optional. A payload that declares neither still submits: `gpu-ops`
falls back to `OPS_DEFAULT_GPUS` for the count, and reports the failure
behaviour as unspecified.

## Invoking a payload

A payload locates its own repository from its own path, the way any script
does. So a dispatcher must call it where it sits in the checkout:

```bash
bash /path/to/checkout/payloads/train.sh
```

Not `exec`. A dispatcher usually sets a trap to record the payload's exit
status, and `exec` replaces the shell and takes the trap with it.

Never inline a payload's text into a generated job script. The scheduler
spools that script to its own directory, which moves the payload out of its
repository and breaks every path it resolves from its own location. The
adapter here builds a wrapper that calls the file instead.

This is the dispatcher's problem to solve on the dispatcher's side. A payload
carries no variable and no fallback for it.

## What a caller may set

A dispatcher prepares the machine, so it sets variables a payload may also
declare. Where both do, a value that arrived with the submit wins: the adapter
here reads each name below as `${NAME:-<its own default>}`, so an accepted
`--export` is never silently discarded.

| Variable | Set by the dispatcher because |
|---|---|
| `JOB_ID` | the payload tags its output with the dispatcher's job identifier |
| `PYTHONUNBUFFERED` | output must not be buffered away from the log |
| `PIP_CACHE_DIR`, `XDG_CACHE_HOME`, `JAX_COMPILATION_CACHE_DIR` | caches must not collide between concurrent jobs |
| `WANDB_MODE`, `WANDB_DIR`, `WANDB_API_KEY` | tracking needs a credential and a writable directory |

`PYTHONPATH` is the exception: the adapter prepends the project to whatever is
already there rather than deferring, because the payload must be able to
import the project either way.

A payload that declares one of these still works. It sees the dispatcher's
value in place of its own default, unless the submit carried one.

A dispatcher is also responsible for the dependencies, the GPUs, output
capture and an exit sentinel. A payload never establishes any of those and
never dispatches, schedules or copies anything.

## A payload carries no site value

No host, account, partition, queue, module name, or absolute path outside its
own repository. Not as a default, not in a comment, not in an example.

It prints none of those either. Not a hostname, not a node name, not an
absolute path. A payload's log is read on someone else's screen and pasted
into notes and tickets, so what it echoes is as exposed as what it commits.
Recording which machine ran a job is the dispatcher's business.

This matters most for the table above. The obvious way to declare one of those
variables is `: "${WANDB_DIR:=/some/path}"`, and the only path an author knows
is the real one on their machine. Do not write it. A default must be
repository-relative or a bare name; the real location arrives from the
dispatcher, which is the entire reason it appears in that table.

A payload lives in a repository that may be public. This rule is what keeps it
publishable, and it is the one rule a scheduler-command check cannot enforce
for you.

## How gpu-ops reads a payload

`gpu-ops` parses the declaration block out of the file with `lib/contract.sh`.
It never executes a payload to find out what it is. A payload with no
declaration block parses to nothing and is refused.

Run `gpu-ops describe PAYLOAD` to see what the parser found.
