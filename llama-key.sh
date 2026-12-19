#!/usr/bin/env bash
# llama-key.sh: save (or remove) one llama-server's API key for telemetry (OPS-197). Linux, as root.
#
#   sudo ./llama-key.sh sally            asks for the key at a hidden prompt
#   ... | sudo ./llama-key.sh sally --stdin    reads it from one line of stdin (scripts)
#   sudo ./llama-key.sh sally --remove   deletes it
#
# The key goes to secrets/llama_<name>.key: 0400, owned by telemetry's run user (the owner of
# secrets/pane_token), inside secrets/, which install.sh made root's (0750). telemetry/llama.py reads
# it every cycle and sends it only to that server's own address on this box (LLAMA_METRICS in .env,
# plain http on 127.0.0.1 or [::1]). It is never on a command line, in .env or in a log.
set -euo pipefail
# Patterns here mean ASCII; pinned as in install.sh (Nov 13; OPS-168).
export LC_ALL=C

say() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
report() {
    printf '\n\033[1;31m!!! %s\033[0m\n    Did:      %s\n    Expected: %s\n    Got:      %s\n    Next:     %s\n' \
        "$1" "$2" "$3" "$4" "$5" >&2
}

INSTALL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
name="${1:-}" mode="${2:-prompt}"
if [[ ! "$name" =~ ^[a-z0-9][a-z0-9-]{0,31}$ || ! "$mode" =~ ^(prompt|--stdin|--remove)$ || $# -gt 2 ]]; then
    report "usage" "read the command line" "llama-key.sh NAME [--stdin | --remove]" "'${*:0:80}'" \
        "NAME is the server's name in LLAMA_METRICS (lower case). Nothing was changed."
    exit 2
fi
if [[ "$(id -u)" -ne 0 ]]; then
    report "needs root" "check who's running this" "root (sudo)" "uid $(id -u)" "run: sudo $0 $*. Nothing was changed."
    exit 2
fi

dir="$INSTALL_DIR/secrets" key="$INSTALL_DIR/secrets/llama_$name.key" tok="$INSTALL_DIR/secrets/pane_token"
# Only a root-owned secrets/ is safe to write in: the run user must not be able to swap what's in it
# (install.sh's secure_token, Errata OPS-47).
if [[ -L "$dir" || ! -d "$dir" || "$(stat -c %U "$dir")" != root || "$(stat -c %a "$dir")" != 750 ]]; then
    got="nothing there"
    if [[ -L "$dir" ]]; then got="a symlink"; elif [[ -d "$dir" ]]; then got="$(stat -c '%U, mode %a' "$dir")"; fi
    report "secrets/ isn't install.sh's" "check $dir" "a plain directory, owned by root, mode 0750" "$got" \
        "run install.sh on this box first (it makes secrets/). Nothing was changed."
    exit 1
fi
# The run user is whoever owns the Pane token, as install.sh set it.
if [[ -L "$tok" || ! -f "$tok" ]]; then
    report "no Pane token to take the run user from" "check $tok" "the token install.sh saved" "nothing usable there" \
        "set this box up with install.sh first. Nothing was changed."
    exit 1
fi
run_user="$(stat -c %U "$tok")"
group="$(id -gn "$run_user")"

if [[ "$mode" == --remove ]]; then
    if [[ -e "$key" || -L "$key" ]]; then
        rm -rf -- "$key"
        say "Removed $name's key. telemetry stops sending it from its next run."
    else
        say "There was no key for $name. Nothing to remove."
    fi
    exit 0
fi

if [[ "$mode" == --stdin ]]; then
    IFS= read -r value || true
else
    if [[ ! -r /dev/tty ]]; then
        report "no terminal to ask on" "open /dev/tty" "a terminal" "none" "pipe the key in with --stdin. Nothing was changed."
        exit 2
    fi
    printf "%s's API key (hidden; it's the server's --api-key): " "$name" >/dev/tty
    IFS= read -rs value </dev/tty || true
    printf '\n' >/dev/tty
fi
value="${value%$'\r'}"
if [[ ! "$value" =~ ^[!-~]{8,512}$ ]]; then
    report "that isn't a key" "read the key" "8 to 512 printable characters with no spaces" \
        "${#value} character(s) that don't fit" "paste the server's --api-key value on its own. Nothing was changed."
    exit 2
fi

tmp="$(mktemp "$dir/.llama_$name.XXXXXX")"
printf '%s' "$value" > "$tmp"
unset value
chown -h "$run_user:$group" "$tmp"
chmod 0400 "$tmp"
# Anything planted at the name (a link, a directory) goes first, and mv -T never moves into a directory.
if [[ -L "$key" || ( -e "$key" && ! -f "$key" ) ]]; then rm -rf -- "$key"; fi
mv -f -T "$tmp" "$key"
say "Saved $name's key to $key (0400, $run_user). telemetry reads it on its next run (within a minute)."
grep -qsE "^LLAMA_METRICS=(.*,)?$name=" "$INSTALL_DIR/.env" \
    || say "$name isn't in LLAMA_METRICS yet: add it with install.sh --llama-metrics (README, \"llama-server\")."
