#!/usr/bin/env bash
# Backend adapter for a Slurm style batch scheduler reached over ssh.
#
# ops.sh calls this file as: adapter.sh ACTION [ARG...]
#   submit                  the job description arrives in the OPS_* variables
#   status [JOB_ID]
#   logs   JOB_ID [--follow]
#   pull   PATH             a path relative to the checkout root
#   cancel JOB_ID
#   shell
#
# Arguments are already validated by ops.sh. Every configured value comes
# from the environment ops.sh loaded from the config layers; this file holds
# no host, user, account, partition or path of its own. SLURM_* keys are
# this adapter's own; OPS_* keys are the dispatcher's.
set -euo pipefail

die() {
    echo "ERROR: $*" >&2
    exit 1
}

require_env() {
    local var value missing=""
    for var in "$@"; do
        eval "value=\${$var:-}"
        [ -n "$value" ] || missing="$missing $var"
    done
    if [ -n "$missing" ]; then
        echo "ERROR: missing value(s):$missing" >&2
        echo "       Set them in .gpu-ops (project) or .env (site)." >&2
        echo "       .env.example and .gpu-ops.example explain every key." >&2
        exit 1
    fi
}

require_env SLURM_REMOTE_USER SLURM_REMOTE_HOST SLURM_REMOTE_ROOT SLURM_NAMESPACE OPS_REPO_NAME

# The full exclude list: the site floor plus the project's own outputs.
EXCLUDES="${OPS_RSYNC_EXCLUDES:-} ${OPS_RSYNC_EXTRA:-}"

# Checked here, before anything touches the network. This list is the only
# thing deciding what leaves the local disk, the sync runs with --delete, and
# an empty list looks exactly like a correct one. An unset or credential-free
# list is a configuration bug, not a request to send everything.
# All three are dot FILES, so the `.*/` directory pattern does not cover them
# and each has to be named. .env and .gpu-ops hold credentials and site
# values; .git in a worktree holds the path of the main checkout.
for required in .env .gpu-ops .git; do
    case " $EXCLUDES " in
        *" $required "*) ;;
        *) die "the exclude list must contain $required. Refusing to run. See OPS_RSYNC_EXCLUDES in .env.example." ;;
    esac
done
unset required

# The account is shared. An empty or nested namespace would put this
# operator's files in somebody else's tree.
case "$SLURM_NAMESPACE" in
    ''|.|/|./|*/*) die "SLURM_NAMESPACE must be your own subdirectory name, not '$SLURM_NAMESPACE'." ;;
esac

ADAPTER_DIR="${OPS_ADAPTER_DIR:-$(cd "$(dirname "$0")" && pwd)}"
HEADER_TEMPLATE="$ADAPTER_DIR/header.template"
PREAMBLE="$ADAPTER_DIR/preamble.sh"

DEST="$SLURM_REMOTE_USER@$SLURM_REMOTE_HOST"
SSH_OPTS="${SLURM_SSH_OPTS:--o BatchMode=yes}"

# One TCP connection for the whole action. A submit is half a dozen ssh and
# rsync calls in quick succession, and the login host rate-limits connection
# bursts: the first few connect, the next is accepted and then stalls
# forever. Multiplexing rides every call over one master connection, so an
# action costs one connection however many commands it runs.
# The socket lives under ~/.ssh: a unix socket path is capped at ~104 bytes
# INCLUDING the random suffix ssh appends while it starts the master, so a
# repository path is too long. %C hashes target and user into a fixed name.
mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh" 2>/dev/null || true
SSH_OPTS="$SSH_OPTS -o ControlMaster=auto -o ControlPersist=120 -o ControlPath=$HOME/.ssh/gpu-ops-%C"
# Keepalives, appended after the configured options so a value in
# SLURM_SSH_OPTS wins: ssh takes the first occurrence of an option. The
# alarm below bounds every non-interactive call, but `logs --follow` and
# `shell` run without one, and without keepalives a dropped connection
# leaves them holding one of the account's session slots until TCP gives
# up on its own, hours later.
SSH_OPTS="$SSH_OPTS -o ServerAliveInterval=15 -o ServerAliveCountMax=4"
REMOTE_BASE="$SLURM_REMOTE_ROOT/$SLURM_NAMESPACE"
REMOTE_CHECKOUT="$REMOTE_BASE/$OPS_REPO_NAME"
REMOTE_OPS_DIR="$REMOTE_BASE/.ops"
LOG_DIR="${OPS_LOG_DIR:-logs}"

# A connect timeout does not bound a session that connects and then stalls,
# so every non-interactive call gets a hard alarm as well.
SSH_TIMEOUT="${OPS_SSH_TIMEOUT:-90}"
RSYNC_TIMEOUT="${OPS_RSYNC_TIMEOUT:-900}"

# shellcheck disable=SC2086
remote() {
    perl -e 'alarm shift; exec @ARGV' "$SSH_TIMEOUT" \
        ssh $SSH_OPTS "$DEST" "$@"
}

# shellcheck disable=SC2086
remote_rsync() {
    perl -e 'alarm shift; exec @ARGV' "$RSYNC_TIMEOUT" \
        rsync -az -e "ssh $SSH_OPTS" "$@"
}

# Wrap a value in single quotes for a remote shell, escaping any it holds.
quote_single() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# Splits the pattern list into RSYNC_EXCLUDE_ARGS. Globbing stays off while
# it is split: the patterns are globs, and any that matched a file in the
# current directory would collapse to that filename and stop protecting
# everything else it covers. The sync runs with --delete, so a collapsed
# exclude deletes remote files.
build_rsync_excludes() {
    local pat
    RSYNC_EXCLUDE_ARGS=()
    set -f
    for pat in $EXCLUDES; do
        RSYNC_EXCLUDE_ARGS+=("--exclude=$pat")
    done
    set +f
}

# ----------------------------------------------------------- job script

render_header() {
    [ -f "$HEADER_TEMPLATE" ] || die "missing $HEADER_TEMPLATE"
    sed \
        -e "s|{{JOB_NAME}}|${OPS_JOB_NAME:-job}|g" \
        -e "s|{{PARTITION}}|$SLURM_PARTITION|g" \
        -e "s|{{TIME_LIMIT}}|$OPS_TIME|g" \
        -e "s|{{NODES}}|${SLURM_NODES:-1}|g" \
        -e "s|{{NTASKS}}|${SLURM_NTASKS:-1}|g" \
        -e "s|{{CPUS}}|${SLURM_CPUS:-8}|g" \
        -e "s|{{MEM}}|${SLURM_MEM:-32G}|g" \
        -e "s|{{GPU_RESOURCE}}|$1|g" \
        -e "s|{{OUTPUT_PATH}}|$REMOTE_CHECKOUT/$LOG_DIR/%x-%j.out|g" \
        -e "s|{{ERROR_PATH}}|$REMOTE_CHECKOUT/$LOG_DIR/%x-%j.err|g" \
        "$HEADER_TEMPLATE"
}

# The count in the resource string follows this job's GPU count, so one
# configured string serves jobs of different widths.
gpu_resource() {
    local gres="${SLURM_GPU_RESOURCE:-gpu}" want="${OPS_GPUS:-1}"
    case "$gres" in
        *:[0-9]*) echo "${gres%:*}:$want" ;;
        *)        echo "$gres:$want" ;;
    esac
}

# The job script is a wrapper: header, node preamble, then a call to the
# payload where it sits in the checkout. The payload's text is never inlined.
# The scheduler spools this wrapper to its own directory, so inlining would
# move the payload out of its repository and break every relative path it
# resolves from its own location.
build_job_script() {
    local payload="$1" dest="$2" gres="$3"
    [ -f "$payload" ] || die "the payload $OPS_PAYLOAD is not in the checkout."
    [ -f "$PREAMBLE" ] || die "missing $PREAMBLE"
    # The header carries the partition and the remote log paths, so do not
    # let it exist at the process umask even briefly.
    ( umask 077; : > "$dest" )
    render_header "$gres" > "$dest"
    printf '\n' >> "$dest"
    cat "$PREAMBLE" >> "$dest"
    # Not exec: exec would replace this shell and take the preamble's EXIT
    # trap with it, so the sentinel file the watchdog waits for would never
    # be written. Run the payload as a child and let the trap fire after it.
    # Through WORKDIR, not REMOTE_CHECKOUT: the preamble pins WORKDIR to an
    # absolute path and ends with a cd into it, so a login-home-relative
    # REMOTE_CHECKOUT written here literally would miss after that cd.
    printf '\nbash "$WORKDIR"/%s\n' "$(quote_single "$OPS_PAYLOAD")" >> "$dest"
}

# The job variables travel as a file the preamble sources, not as a comma
# separated submit option, so a value may itself contain a comma.
build_vars_file() {
    local dest="$1" line name value
    {
        echo "export WORKDIR=$(quote_single "$REMOTE_CHECKOUT")"
        echo "export OPS_CONFIG_FILE=$(quote_single "$REMOTE_OPS_DIR/env")"
        echo "export OPS_LOG_DIR=$(quote_single "$LOG_DIR")"
        echo "export OPS_GPUS=$(quote_single "${OPS_GPUS:-1}")"
        echo "export OPS_REPO_NAME=$(quote_single "$OPS_REPO_NAME")"
        while IFS= read -r line || [ -n "$line" ]; do
            [ -n "$line" ] || continue
            name="${line%%=*}"
            value="${line#*=}"
            case "$name" in
                ''|*[!A-Za-z0-9_]*) continue ;;
            esac
            echo "export $name=$(quote_single "$value")"
        done < "${OPS_EXPORTS_FILE:-/dev/null}"
    } > "$dest"
}

# --------------------------------------------------------------- actions

action_submit() {
    require_env SLURM_PARTITION
    [ -n "${OPS_REPO:-}" ] || die "OPS_REPO is not set; run this through ops.sh."
    [ -n "${OPS_PAYLOAD:-}" ] || die "OPS_PAYLOAD is not set; run this through ops.sh."
    [ -n "${OPS_TIME:-}" ] || die "no time limit for this job."

    local stamp gres job_local vars_local job_remote vars_remote
    stamp="$(date -u '+%Y%m%dT%H%M%SZ')-$$"
    gres="$(gpu_resource)"

    # The scheduler does not create the log directory, and a job that
    # cannot write its output fails without saying why.
    remote "mkdir -p $(quote_single "$REMOTE_CHECKOUT/$LOG_DIR") $(quote_single "$REMOTE_OPS_DIR")" \
        || die "cannot create the remote directories. Check SLURM_REMOTE_ROOT, SLURM_NAMESPACE and your ssh key."

    # --delete keeps the remote checkout in step with the local one. That
    # cuts both ways: a queued job reads its scripts out of the checkout
    # when it starts, so a sync from a DIFFERENT source tree deletes files
    # out from under every job still waiting. Refuse that combination. The
    # stamp identifies the last synced source; same source + queued jobs is
    # the normal many-submits case and passes.
    local local_src remote_state last_src queued
    local_src="$(git -C "$OPS_REPO" rev-parse HEAD 2>/dev/null || echo unknown)"
    remote_state="$(remote "cat $(quote_single "$REMOTE_OPS_DIR/sync-stamp-$OPS_REPO_NAME") 2>/dev/null; echo '@@'; \
        squeue -h -u $(quote_single "$SLURM_REMOTE_USER") -o %i 2>/dev/null | wc -l" 2>/dev/null || echo '@@')"
    last_src="$(printf '%s' "$remote_state" | sed 's/@@.*//' | tr -d '[:space:]')"
    queued="$(printf '%s' "$remote_state" | sed 's/.*@@//' | tr -d '[:space:]')"
    case "$queued" in ''|*[!0-9]*) queued=0 ;; esac
    if [ -n "$last_src" ] && [ "$last_src" != "$local_src" ] && [ "$queued" -gt 0 ] \
        && [ "${OPS_FORCE_SYNC:-0}" != "1" ]; then
        echo "ERROR: the remote checkout was last synced from a different source tree" >&2
        echo "       and $queued job(s) are still queued or running against it." >&2
        echo "       Syncing now would delete files those jobs read at start." >&2
        echo "       Either wait them out, use a separate OPS_REPO_NAME for this" >&2
        echo "       work, or resubmit with OPS_FORCE_SYNC=1 if you own every job." >&2
        exit 2
    fi

    # Excluded paths are protected from --delete, so remote logs, run
    # outputs and caches survive a push.
    # rsync chatter goes to stderr, here and below: submit's stdout is the
    # job id and nothing else, and openrsync reports skipped deletions on
    # stdout, which once landed in the captured id.
    build_rsync_excludes
    remote_rsync --delete ${RSYNC_EXCLUDE_ARGS[@]+"${RSYNC_EXCLUDE_ARGS[@]}"} \
        "$OPS_REPO/" "$DEST:$REMOTE_CHECKOUT/" >&2 \
        || die "rsync of the checkout failed."
    remote "printf '%s\n' $(quote_single "$local_src") > $(quote_single "$REMOTE_OPS_DIR/sync-stamp-$OPS_REPO_NAME")" || true

    # The preamble reads this on the node for any value the submit did not
    # carry, so the merged config travels too. No --chmod: macOS openrsync
    # rejects it. The file is created 0600 locally and -a carries the mode.
    if [ -n "${OPS_CONFIG_FILE:-}" ] && [ -f "$OPS_CONFIG_FILE" ]; then
        remote_rsync "$OPS_CONFIG_FILE" "$DEST:$REMOTE_OPS_DIR/env" >&2 \
            || die "rsync of the configured values failed."
    fi

    job_local="$(mktemp -t opsjob)"
    vars_local="$(mktemp -t opsvars)"
    # It holds every job variable in plaintext, a tracking key included, and
    # the job script holds the rendered header. Remove both on every exit
    # path: a rsync failure below is the likeliest outcome of all, and
    # without the trap it would leave them in the temp dir.
    chmod 600 "$vars_local" 2>/dev/null || true
    trap 'rm -f "${job_local:-}" "${vars_local:-}"' EXIT
    build_job_script "$OPS_REPO/$OPS_PAYLOAD" "$job_local" "$gres"
    build_vars_file "$vars_local"

    # Sweep old job files before writing new ones. The variables file cannot
    # be deleted right after sbatch, because the preamble sources it when the
    # job finally starts, so it has to outlive the queue wait. It must not
    # outlive it by much: it holds every --export value in plaintext, and the
    # remote account may be shared.
    remote "find $(quote_single "$REMOTE_OPS_DIR") -maxdepth 1 \
        \\( -name 'job-*.sh' -o -name 'vars-*.sh' -o -name 'env' \\) \
        -mtime +${OPS_KEEP_DAYS:-7} -delete 2>/dev/null; true" || true

    job_remote="$REMOTE_OPS_DIR/job-$stamp.sh"
    vars_remote="$REMOTE_OPS_DIR/vars-$stamp.sh"
    remote_rsync "$job_local" "$DEST:$job_remote" >&2 || die "rsync of the job script failed."
    remote_rsync "$vars_local" "$DEST:$vars_remote" >&2 \
        || die "rsync of the job variables failed."
    rm -f "$job_local" "$vars_local"
    trap - EXIT

    # Everything sized is already in the header. The submit line carries
    # only what the header cannot know: the optional account and the
    # pointer to this job's variables.
    # No cd first: SLURM_REMOTE_ROOT may be login-home-relative, and the
    # shell ssh lands in is the base every rsync above used. The header
    # carries checkout-prefixed log paths, and the job's own working
    # directory comes from WORKDIR in the variables file, so nothing needs
    # the submit directory to be the checkout.
    local cmd out job_id
    cmd="sbatch"
    if [ -n "${SLURM_ACCOUNT:-}" ]; then
        cmd="$cmd --account=$(quote_single "$SLURM_ACCOUNT")"
    fi
    cmd="$cmd --export=ALL,OPS_VARS_FILE=$vars_remote"
    cmd="$cmd $(quote_single "$job_remote")"

    out="$(remote "$cmd" 2>&1)" || {
        echo "$out" >&2
        die "the scheduler refused the job. The message above is from the submit command."
    }
    job_id="$(printf '%s\n' "$out" \
        | awk '{ f=$NF; if (f ~ /^[0-9]+$/) id=f } END { print id }')"
    if [ -z "$job_id" ]; then
        echo "$out" >&2
        die "no job id in the submit output above. Treat the job as not submitted and check the queue by hand."
    fi

    # The id is the only thing on stdout, so a caller can capture it.
    echo "$job_id"
}

# A finished job drops out of the queue listing, and the listing command
# then errors instead of printing nothing. The accounting command answers
# for those, so a terminal state is always reported.
action_status() {
    local job="${1:-}"
    if [ -n "$job" ]; then
        remote "squeue -j $(quote_single "$job") -o '%.12i %.14j %.4t %.10M %.20r' 2>/dev/null; \
            sacct -j $(quote_single "$job") --format=JobID,State,ExitCode,Elapsed,Reason 2>/dev/null | head -20; true"
    else
        remote "squeue -u $(quote_single "$SLURM_REMOTE_USER") -o '%.12i %.14j %.4t %.10M %.20r'; true"
    fi
}

action_logs() {
    local job="" follow=0 arg base
    for arg in "$@"; do
        case "$arg" in
            --follow) follow=1 ;;
            *) job="$arg" ;;
        esac
    done
    [ -n "$job" ] || die "logs needs a job id."
    base="$REMOTE_CHECKOUT/$LOG_DIR"
    # -q suppresses tail's "==> path <==" banner, which would otherwise print
    # the resolved remote path into the operator's terminal and from there
    # into notes, tickets and transcripts. Same reason for 2>/dev/null: a
    # pending job has no log file yet and tail names the full path when it
    # cannot open one.
    if [ "$follow" -eq 1 ]; then
        # shellcheck disable=SC2086
        exec ssh $SSH_OPTS "$DEST" \
            "tail -q -f $(quote_single "$base")/*$job*.out $(quote_single "$base")/*$job*.err 2>/dev/null"
    fi
    # `; true` keeps the exit code about the connection only: a pending job
    # has no log file yet, and that is not a transport failure.
    remote "tail -q -n 40 $(quote_single "$base")/*$job*.out 2>/dev/null; \
        echo '--- stderr ---'; tail -q -n 20 $(quote_single "$base")/*$job*.err 2>/dev/null; \
        echo '--- exit ---'; cat $(quote_single "$base")/*$job*.exit 2>/dev/null; true"
}

action_pull() {
    local rel="${1:-}"
    [ -n "$rel" ] || die "pull needs a path relative to the checkout root."
    case "$rel" in
        /*|*..*) die "pull takes a path inside the checkout, not '$rel'." ;;
    esac
    # Land in this repository's ignored state dir, not in the consumer
    # checkout. Job logs carry host names, paths and job ids, and the consumer
    # checkout is the repository that must never gain any of them.
    # Not configurable on purpose. An override would let one line in a
    # personal config undo the containment this function exists for.
    local dest_root dest
    dest_root="$OPS_ROOT/.ops-state/pulled"
    dest="$dest_root/$(dirname "$rel")"
    mkdir -p "$dest"
    remote_rsync "$DEST:$REMOTE_CHECKOUT/$rel" "$dest/" || return 1
    echo "pulled to $dest_root/$rel"
}

action_cancel() {
    local job="${1:-}"
    [ -n "$job" ] || die "cancel needs a job id."
    remote "scancel $(quote_single "$job"); true"
    echo "cancel sent for job $job"
}

# Interactive: no alarm wrapper and no batch mode, so a login shell and a
# key passphrase prompt both work.
action_shell() {
    # shellcheck disable=SC2086
    exec ssh -t $SSH_OPTS "$DEST"
}

ACTION="${1:-}"
shift || true
case "$ACTION" in
    submit) action_submit "$@" ;;
    status) action_status "$@" ;;
    logs)   action_logs "$@" ;;
    pull)   action_pull "$@" ;;
    cancel) action_cancel "$@" ;;
    shell)  action_shell "$@" ;;
    *) die "unknown adapter action '$ACTION'." ;;
esac
