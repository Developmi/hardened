#!/usr/bin/env bash
# Create or complete the SOPS-encrypted secrets of one app on one host.
#   scripts/seed-secrets.sh HOST APP [--check] [--replace NAME]... [--rotate-immutable]
# apps/HOST/APP/secrets.spec lists the secrets (names only, never values):
#   file secrets.sops.env            # an encrypted file; its type comes from the extension (env, yaml, json)
#   NAME ask                         # prompted, hidden; a trailing '# text' on any line is shown before the prompt
#   NAME plain                       # prompted, visible (user names)
#   NAME generate=hex32              # random, 32 bytes as hex
#   NAME hash=bcrypt image=NAME@sha256:...   # prompted, hidden, hashed by that pinned image (python + bcrypt)
#   NAME derive=postgres://u:{OTHER}@db/x     # built from other secrets of the same file, rebuilt when they change
#   flags: immutable (never replaced without --rotate-immutable), quote=single (stored as 'value')
# Who can decrypt comes from .sops.yaml: the creation rule that matches apps/HOST/... lists the recipients.
# Safe to rerun: existing values are kept, only missing ones are asked. Values travel through pipes and
# shell variables only: never arguments, logs or plain temporary files.
set -euo pipefail

SOPS="${SOPS:-$(command -v sops || echo hardened/tools/bin/sops)}"
die() { echo "error: $*" >&2; exit 1; }

host="${1:-}"; app="${2:-}"; [ -n "$host" ] && [ -n "$app" ] || die "usage: seed-secrets.sh HOST APP [--check] [--replace NAME]... [--rotate-immutable]"
shift 2
check=0; rotate=0; replace=()
while [ $# -gt 0 ]; do
    case "$1" in
        --check) check=1 ;;
        --rotate-immutable) rotate=1 ;;
        --replace) [ $# -ge 2 ] || die "--replace needs a name"; replace+=("$2"); shift ;;
        *) die "unknown option $1" ;;
    esac
    shift
done

cd "${SEED_ROOT:-$(git rev-parse --show-toplevel)}"
dir="apps/$host/$app"; spec="$dir/secrets.spec"
[ -f "$spec" ] || die "$spec not found (declare the secret names there)"

# --- parse the spec: parallel arrays, one entry per secret ------------------------------------
files=(); s_file=(); s_name=(); s_mode=(); s_flags=(); s_image=(); s_tpl=(); s_desc=()
while read -r a b rest; do
    case "$a" in ''|'#'*) continue ;; esac
    if [ "$a" = file ]; then
        case "$b" in *.sops.env|*.sops.yaml|*.sops.yml|*.sops.json) ;; *) die "file '$b' must be named *.sops.(env|yaml|yml|json)" ;; esac
        files+=("$b"); continue
    fi
    [ "${#files[@]}" -gt 0 ] || die "$spec: a secret before any 'file' line"
    [[ "$a" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "$spec: bad secret name '$a'"
    img=""; flags=""; tpl_more=""
    desc=$(printf '%s' "$rest" | sed -nE 's/^(.*[[:space:]])?#[[:space:]]*(.*)$/\2/p')   # the comment doubles as the prompt's description
    rest=$(printf '%s' "$rest" | sed -E 's/(^|[[:space:]])#.*$//')   # an inline comment starts at a '#' after a space
    for w in $rest; do
        case "$w" in
            image=*) img="${w#image=}" ;;
            immutable|quote=single) flags+=" $w" ;;
            *) case "$b" in derive=*) tpl_more+=" $w" ;; *) die "$spec: unknown word '$w' for $a" ;; esac ;;   # a derive template may hold spaces
        esac
    done
    case "$b" in
        ask|plain|generate=hex32|derive=?*) ;;
        hash=bcrypt) [[ "$img" =~ ^[^@[:space:]]+@sha256:[0-9a-f]{64}$ ]] || die "$spec: $a needs image=name@sha256:<digest>" ;;
        *) die "$spec: unknown mode '$b' for $a" ;;
    esac
    s_file+=("${files[-1]}"); s_name+=("$a"); s_mode+=("$b"); s_flags+=("$flags"); s_image+=("$img"); s_desc+=("$desc"); case "$b" in derive=*) s_tpl+=("${b#derive=}$tpl_more") ;; *) s_tpl+=("") ;; esac
done < "$spec"
[ "${#s_name[@]}" -gt 0 ] || die "$spec declares no secret"

ftype() { case "$1" in *.env) echo dotenv ;; *.json) echo json ;; *) echo yaml ;; esac; }
names_in() { # names stored in an encrypted file, top level only
    "$SOPS" decrypt "$1" | sed -n -E 's/^([A-Za-z_][A-Za-z0-9_]*)[=:].*/\1/p'
}
in_list() { local x="$1"; shift; local y; for y in "$@"; do [ "$x" = "$y" ] && return 0; done; return 1; }
idx_of() { local i; for i in "${!s_name[@]}"; do [ "${s_file[$i]}" = "$1" ] && [ "${s_name[$i]}" = "$2" ] && { echo "$i"; return 0; }; done; return 1; }

# --- decide what to write ----------------------------------------------------------------------
todo=()   # indexes of secrets to (re)write
problems=0
for f in $(printf '%s\n' "${files[@]}" | awk '!seen[$0]++'); do
    path="$dir/$f"; declared=()
    for i in "${!s_name[@]}"; do [ "${s_file[$i]}" = "$f" ] && declared+=("${s_name[$i]}"); done
    if [ -e "$path" ]; then
        mapfile -t have < <(names_in "$path")
        for n in "${have[@]}"; do in_list "$n" "${declared[@]}" || { echo "error: $path holds '$n', which $spec does not declare" >&2; problems=1; }; done
    else
        have=()
    fi
    for i in "${!s_name[@]}"; do
        [ "${s_file[$i]}" = "$f" ] || continue
        if ! in_list "${s_name[$i]}" "${have[@]}"; then todo+=("$i"); echo "missing: $path ${s_name[$i]}" >&2; fi
    done
done
for r in "${replace[@]}"; do
    found=0
    for i in "${!s_name[@]}"; do
        [ "${s_name[$i]}" = "$r" ] || continue
        found=1
        if [[ "${s_flags[$i]}" == *immutable* && "$rotate" -ne 1 ]]; then
            echo "error: $r is immutable; use --rotate-immutable only if you really mean to rotate it" >&2; problems=1
        elif ! in_list "$i" "${todo[@]}"; then todo+=("$i"); fi
    done
    [ "$found" = 1 ] || { echo "error: $r is not declared in $spec" >&2; problems=1; }
done
[ "$problems" = 0 ] || exit 1
# A derived secret is rebuilt whenever a secret it is built from is written.
for i in "${!s_name[@]}"; do
    [ -n "${s_tpl[$i]}" ] || continue
    for k in "${todo[@]}"; do
        [ "${s_file[$k]}" = "${s_file[$i]}" ] && [[ "${s_tpl[$i]}" == *"{${s_name[$k]}}"* ]] && ! in_list "$i" "${todo[@]}" && todo+=("$i")
    done
done
if [ "$check" = 1 ]; then [ "${#todo[@]}" -eq 0 ] && { echo "all secrets present"; exit 0; } || exit 1; fi
[ "${#todo[@]}" -gt 0 ] || { echo "nothing to do: every declared secret exists"; exit 0; }

# --- collect the values (no write happens before every prompt succeeded) ------------------------
vals=(); declare -A newval=()
valid() { # value must be one safe line
    [ -n "$2" ] || die "$1 is empty"
    case "$2" in *$'\n'*|*\"*|*\\*|*$'\r'*|*$'\t'*) die "$1 must not contain quotes, backslashes or control characters" ;; esac
}
describe() { [ -z "${s_desc[$1]}" ] || echo "${s_name[$1]}: ${s_desc[$1]}" >&2; }   # what to enter, from the spec comment
value_of() { # current value of a secret of the same file: freshly collected, else the stored one
    local i k
    for k in "${!s_name[@]}"; do [ "${s_file[$k]}" = "$1" ] && [ "${s_name[$k]}" = "$2" ] && i="$k"; done
    [ -n "${i:-}" ] || die "derived secret refers to '$2', which $spec does not declare for $1"
    if [ "${newval[$i]+set}" ]; then printf '%s' "${newval[$i]}"; else
        [ -e "$dir/$1" ] || die "derived secret needs $2, which is not stored yet"
        "$SOPS" decrypt --extract "[\"$2\"]" "$dir/$1"
    fi
}
for i in "${todo[@]}"; do
    n="${s_name[$i]}"; m="${s_mode[$i]}"
    [ -z "${s_tpl[$i]}" ] || continue
    case "$m" in
        generate=hex32) v="$(openssl rand -hex 32)" ;;
        plain) describe "$i"; read -rp "$n: " v || die "no input for $n"; valid "$n" "$v" ;;
        ask) describe "$i"; read -rsp "$n: " v || die "no input for $n"; echo >&2; valid "$n" "$v" ;;
        hash=bcrypt)
            describe "$i"; read -rsp "$n (will be hashed): " v || die "no input for $n"; echo >&2; valid "$n" "$v"
            v="$(printf '%s' "$v" | docker run --rm -i --network none --read-only --cap-drop ALL --entrypoint python "${s_image[$i]}" \
                -c 'import sys,bcrypt;print(bcrypt.hashpw(sys.stdin.buffer.read(),bcrypt.gensalt(12)).decode())')"
            [[ "$v" =~ ^\$2[aby]\$[0-9]{2}\$.{53}$ ]] || die "the hash image did not return a bcrypt hash"
            ;;
    esac
    if [[ "${s_flags[$i]}" == *quote=single* ]]; then
        case "$v" in *\'*) die "$n must not contain single quotes" ;; esac
        v="'$v'"
    fi
    newval[$i]="$v"
done
for i in "${todo[@]}"; do
    [ -n "${s_tpl[$i]}" ] || continue
    v="${s_tpl[$i]}"
    while [[ "$v" =~ \{([A-Za-z_][A-Za-z0-9_]*)\} ]]; do
        ref="${BASH_REMATCH[1]}"; dep="$(value_of "${s_file[$i]}" "$ref")"
        v="${v//\{$ref\}/$dep}"
    done
    valid "${s_name[$i]}" "$v"
    newval[$i]="$v"
done
for i in "${todo[@]}"; do vals+=("${newval[$i]}"); done

# --- write ---------------------------------------------------------------------------------------
recipients() { grep -c 'recipient' "$1" || true; }
for f in $(printf '%s\n' "${files[@]}" | awk '!seen[$0]++'); do
    path="$dir/$f"; type="$(ftype "$f")"; fidx=(); fval=()
    for k in "${!todo[@]}"; do [ "${s_file[${todo[$k]}]}" = "$f" ] && { fidx+=("${todo[$k]}"); fval+=("${vals[$k]}"); }; done
    [ "${#fidx[@]}" -gt 0 ] || continue
    if [ -e "$path" ]; then
        for k in "${!fidx[@]}"; do
            printf '"%s"' "${fval[$k]}" | "$SOPS" set --value-stdin "$path" "[\"${s_name[${fidx[$k]}]}\"]"
        done
    else
        tmp="$path.tmp"; trap 'rm -f "$tmp"' EXIT
        {
            for k in "${!fidx[@]}"; do
                if [ "$type" = dotenv ]; then printf '%s=%s\n' "${s_name[${fidx[$k]}]}" "${fval[$k]}"
                else printf '%s: "%s"\n' "${s_name[${fidx[$k]}]}" "${fval[$k]}"; fi
            done
        } | "$SOPS" encrypt --filename-override "$path" --input-type "$type" --output-type "$type" /dev/stdin > "$tmp" \
            || die "sops could not encrypt $path (is there a .sops.yaml rule for apps/$host/?)"
        [ "$(recipients "$tmp")" -ge 2 ] || die "$path would have fewer than 2 age recipients: add the operator and the $host server to the rule in .sops.yaml"
        mv "$tmp" "$path"; trap - EXIT
    fi
    # Names and recipients only, never values.
    echo "saved: $path"
    echo "  names: $(for k in "${fidx[@]}"; do printf '%s ' "${s_name[$k]}"; done)"
    echo "  $(recipients "$path") age recipients"
done
