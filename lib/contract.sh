#!/bin/bash
# Payload declaration parser. See CONTRACT.md.
#
# Reads a payload file as text. It never runs one: a payload is a script from
# another repository, and executing it to find out what it is would run the
# job on the operator's machine.
#
# Sourced by ops.sh. Fills these globals:
#   DECL_NAMES     parameter names, in declaration order
#   DECL_KINDS     required | optional, parallel to DECL_NAMES
#   DECL_DEFAULTS  the default as written, empty for a required one
#   DECL_COUNT     how many
#   DECL_GPUS      the GPUS default, or empty when the payload declares none
#   DECL_PARTIAL   the ON_FAILURE default, or empty

DECL_NAMES=()
DECL_KINDS=()
DECL_DEFAULTS=()
DECL_COUNT=0
DECL_GPUS=""
DECL_PARTIAL=""

# GPUS and ON_FAILURE are ordinary declarations that the dispatcher also reads.
# They stay in the parameter list, so --export overrides them like anything
# else.
CONTRACT_GPUS_VAR="GPUS"
CONTRACT_PARTIAL_VAR="ON_FAILURE"

# A declaration is one of:
#   : "${NAME:?message}"              required
#   : "${NAME:=default}"              optional
#   export NAME="${NAME:-default}"    optional, exported
# The leading ": " or "export " matters. Without it a bare "${NAME:=x}" would
# run the expansion as a command, so anything else is not a declaration.
read_declaration() {
    local payload="$1" line parsed name kind def

    DECL_NAMES=(); DECL_KINDS=(); DECL_DEFAULTS=(); DECL_COUNT=0
    DECL_GPUS=""; DECL_PARTIAL=""

    [ -f "$payload" ] || { echo "ERROR: no such payload: $payload" >&2; return 1; }

    while IFS= read -r line || [ -n "$line" ]; do
        # A trailing comment after the declaration is allowed. Without the
        # optional comment group a commented declaration parses to nothing,
        # and the payload's own input silently stops being declared.
        parsed="$(printf '%s\n' "$line" | sed -n \
            's/^[[:space:]]*:[[:space:]]*"\${\([A-Za-z_][A-Za-z0-9_]*\):?.*"[[:space:]]*\(#.*\)\{0,1\}$/\1'$'\t''required'$'\t''/p;
             s/^[[:space:]]*:[[:space:]]*"\${\([A-Za-z_][A-Za-z0-9_]*\):=\(.*\)}"[[:space:]]*\(#.*\)\{0,1\}$/\1'$'\t''optional'$'\t''\2/p;
             s/^[[:space:]]*export[[:space:]]\{1,\}\([A-Za-z_][A-Za-z0-9_]*\)="\${\1:-\(.*\)}"[[:space:]]*\(#.*\)\{0,1\}$/\1'$'\t''optional'$'\t''\2/p')"
        [ -n "$parsed" ] || continue

        name="${parsed%%$'\t'*}"
        kind="${parsed#*$'\t'}"; kind="${kind%%$'\t'*}"
        def="${parsed#*$'\t'}"; def="${def#*$'\t'}"

        DECL_NAMES[$DECL_COUNT]="$name"
        DECL_KINDS[$DECL_COUNT]="$kind"
        DECL_DEFAULTS[$DECL_COUNT]="$def"
        DECL_COUNT=$(( DECL_COUNT + 1 ))

        case "$name" in
            "$CONTRACT_GPUS_VAR")    DECL_GPUS="$def" ;;
            "$CONTRACT_PARTIAL_VAR") DECL_PARTIAL="$def" ;;
        esac
    done < "$payload"

    # A payload may declare GPUS as required, or with something that is not a
    # count. Treat anything unusable as absent and let the caller decide.
    case "$DECL_GPUS" in
        ''|*[!0-9]*) DECL_GPUS="" ;;
    esac
    return 0
}

# Prints what the parser found, in the order the payload declares it.
print_declaration() {
    local i=0
    while [ "$i" -lt "$DECL_COUNT" ]; do
        if [ "${DECL_KINDS[$i]}" = required ]; then
            echo "${DECL_NAMES[$i]} (required)"
        else
            echo "${DECL_NAMES[$i]} = ${DECL_DEFAULTS[$i]}"
        fi
        i=$(( i + 1 ))
    done
}
