#!/bin/bash
# Interactive builder for .env. Sourced by ops.sh for the `setup` verb.
#
# It has no question list of its own: it walks .env.example and turns each
# comment block into the question's help text and each KEY=VALUE line into a
# prompt. One file describes the settings and asks about them, so there is
# no second copy to drift.
#
# A key's section comes from its prefix. OPS_* is the dispatcher and is
# always asked. Any other prefix names a backend: SLURM_* belongs to
# adapters/slurm, VAST_* to adapters/vast, and a backend the operator did
# not pick is skipped. Prompts go to stderr so the terminal works the same
# when stdout is captured.

setup_is_secret() {
    case "$1" in
        *KEY*|*TOKEN*|*SECRET*|*PASSW*|*PWD*|*CRED*|*AUTH*|*SIGN*|*COOKIE*|*SESSION*) return 0 ;;
        *) return 1 ;;
    esac
}

# A placeholder documents the shape of a value, not a value. Never let one
# slide into .env by an operator pressing return.
setup_is_placeholder() {
    case "$1" in
        *example*|*your-*|*your_*|/path/to/*|*"<"*">"*) return 0 ;;
        *) return 1 ;;
    esac
}

setup_prompt() {
    local key="$1" def="$2" help="$3" reply shown
    echo "" >&2
    [ -n "$help" ] && printf '%s\n' "$help" >&2
    shown="$def"
    setup_is_placeholder "$def" && shown=""
    if setup_is_secret "$key"; then
        printf '%s [%s]: ' "$key" "${shown:+set}" >&2
        read -r -s reply
        echo "" >&2
    else
        printf '%s [%s]: ' "$key" "$shown" >&2
        read -r reply
    fi
    [ -n "$reply" ] && SETUP_VALUE="$reply" || SETUP_VALUE="$shown"
}

run_setup() {
    local force=0 arg
    for arg in "$@"; do
        case "$arg" in
            --force) force=1 ;;
            *) die "unknown option $arg. Usage: gpu-ops setup [--force]" ;;
        esac
    done

    local example="$OPS_ROOT/.env.example" dest="$OPS_ROOT/.env"
    [ -f "$example" ] || die "missing $example"
    if [ -f "$dest" ] && [ "$force" -ne 1 ]; then
        die ".env already exists. Edit it directly, or rerun with --force; the old file is kept as .env.bak."
    fi

    echo "gpu-ops setup builds the site file, .env, next to gpu-ops itself." >&2
    echo "Per-project values belong in a .gpu-ops file in each consumer" >&2
    echo "repository instead; see .gpu-ops.example. Return keeps a default." >&2

    local backends
    printf '\nBackends to configure (%s) [slurm]: ' "$(list_backends)" >&2
    read -r backends
    backends="${backends:-slurm}"
    backends="$(printf '%s' "$backends" | tr ',' ' ')"
    local b
    for b in $backends; do
        [ -f "$OPS_ROOT/adapters/$b/adapter.sh" ] || die "unknown backend '$b'. Available: $(list_backends)"
    done

    local tmp
    tmp="$OPS_STATE_DIR/setup.$$"
    mkdir -p "$OPS_STATE_DIR"
    ( umask 077; : > "$tmp" )
    trap 'rm -f "${tmp:-}"' EXIT INT TERM

    echo "# Built by gpu-ops setup. Plain KEY=VALUE lines, no trailing comments" > "$tmp"
    echo "# on value lines. .env.example explains every key." >> "$tmp"

    # The example is read on its own descriptor: the loop body prompts on
    # stdin, and `done < file` would hand the file to those reads too.
    local line key val help="" prefix wanted
    exec 3< "$example"
    while IFS= read -r line <&3 || [ -n "$line" ]; do
        line="${line%$'\r'}"
        case "$line" in
            '#'*)
                line="${line#\#}"
                line="${line# }"
                help="${help:+$help
}$line"
                continue
                ;;
            '')
                help=""
                continue
                ;;
            *=*) ;;
            *) continue ;;
        esac
        key="${line%%=*}"
        val="${line#*=}"
        case "$key" in
            *[!A-Za-z0-9_]*) help=""; continue ;;
        esac

        # OPS_* is always asked; any other prefix is a backend section.
        prefix="$(printf '%s' "${key%%_*}" | tr 'A-Z' 'a-z')"
        if [ "$prefix" != "ops" ]; then
            wanted=0
            for b in $backends; do
                [ "$b" = "$prefix" ] && wanted=1
            done
            if [ "$wanted" -eq 0 ]; then
                help=""
                continue
            fi
        fi

        setup_prompt "$key" "$val" "$help"
        echo "$key=$SETUP_VALUE" >> "$tmp"
        help=""
    done
    exec 3<&-

    if [ -f "$dest" ]; then
        cp -p "$dest" "$dest.bak"
        echo "" >&2
        echo "the previous .env is kept as .env.bak" >&2
    fi
    mv "$tmp" "$dest"
    chmod 600 "$dest"
    trap - EXIT INT TERM
    echo "" >&2
    echo "wrote $dest" >&2

    # A connection test is optional: it costs a login-session slot on a
    # shared host, so it never runs unasked.
    local u h reply
    for b in $backends; do
        [ "$b" = "slurm" ] || continue
        u="$(sed -n 's/^SLURM_REMOTE_USER=//p' "$dest" | head -1)"
        h="$(sed -n 's/^SLURM_REMOTE_HOST=//p' "$dest" | head -1)"
        [ -n "$u" ] && [ -n "$h" ] || continue
        printf 'Test the ssh connection now? It uses one login session. [y/N]: ' >&2
        read -r reply
        case "$reply" in
            y|Y)
                if perl -e 'alarm shift; exec @ARGV' 30 \
                    ssh -o BatchMode=yes "$u@$h" true 2>/dev/null; then
                    echo "ssh: ok" >&2
                else
                    echo "ssh: failed. Check the user, the host and your key, then try gpu-ops shell." >&2
                fi
                ;;
        esac
    done

    # The installed command. Offered, not imposed: an operator may prefer
    # another directory on PATH.
    if ! command -v gpu-ops >/dev/null 2>&1; then
        printf 'Install the gpu-ops command as a symlink in ~/.local/bin? [y/N]: ' >&2
        read -r reply
        case "$reply" in
            y|Y)
                mkdir -p "$HOME/.local/bin"
                ln -sf "$OPS_ROOT/ops.sh" "$HOME/.local/bin/gpu-ops"
                echo "linked ~/.local/bin/gpu-ops" >&2
                case ":$PATH:" in
                    *":$HOME/.local/bin:"*) ;;
                    *)
                        echo "~/.local/bin is not on PATH. Add to your shell profile:" >&2
                        echo '  export PATH="$HOME/.local/bin:$PATH"' >&2
                        ;;
                esac
                ;;
        esac
    fi
}
