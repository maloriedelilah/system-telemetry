#!/usr/bin/env bash
# inbox-root.sh: make, or put back, this box's inbox drop folder (OPS-154). Linux, as root.
#
# Sites hand heartbeats and security events to telemetry by writing files into a folder of their own
# under one drop folder, /var/lib/telemetry/inbox/ (standards:alerts, "The Pane inbox"). Nothing is
# configured per site (Malorie, Dec 4: convention over configuration, and a site never waits on
# monitoring): each site makes its own <site>/ folder there, and telemetry finds it.
#
# The drop folder is root:<telemetry's group>, mode 3753 (Errata, OPS-154):
#   others -wx   any site can create its own subfolder, but can't list the drop folder
#   sticky       nobody can rename or remove another's entry
#   setgid       a new subfolder gets telemetry's group, so telemetry can read it
# A site that deployed before telemetry gets the folder made by Docker (root:root 0755); this puts it
# right. Telemetry's state folder (the pinned owner of each inbox) is made too: run user, 0700.
#
# install.sh runs this, and so does update.sh's finish on every release, so a box picks up a change
# here on its next update with nothing typed. Usage: inbox-root.sh <telemetry's run user>
# Tests may set TELEMETRY_INBOX_ROOT and TELEMETRY_INBOX_STATE.
set -euo pipefail
# Patterns here mean ASCII; pinned as in install.sh and update.sh (Nov 13, and pane's add-access.sh, OPS-168).
export LC_ALL=C

say() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
report() {
    printf '\n\033[1;31m!!! %s\033[0m\n    Did:      %s\n    Expected: %s\n    Got:      %s\n    Next:     %s\n' \
        "$1" "$2" "$3" "$4" "$5" >&2
}

user="${1:-}"
root="${TELEMETRY_INBOX_ROOT:-/var/lib/telemetry/inbox}"
state="${TELEMETRY_INBOX_STATE:-/var/lib/telemetry/state}"

if [[ "$(id -u)" != 0 ]]; then
    report "inbox-root.sh needs root" "made the inbox drop folder" "root" "uid $(id -u)" \
        "run it with sudo (install.sh and update.sh do)"
    exit 1
fi
if [[ -z "$user" ]] || ! group="$(id -gn -- "$user" 2>/dev/null)"; then
    report "no such run user" "looked up telemetry's run user" "a user on this box" "'${user:0:40}'" \
        "pass the user telemetry's service runs as"
    exit 1
fi

# Not a link, not a file: a folder we can put right, or nothing yet.
plain_or_missing() {   # what path
    if [[ -L "$2" || ( -e "$2" && ! -d "$2" ) ]]; then
        report "the inbox $1 isn't a plain directory" "checked $2" "a directory, or nothing yet" \
            "a symlink or a file" "move it aside and run this again (or the next update will). Nothing was changed."
        exit 1
    fi
}

for p in "$root" "$state"; do
    parent="$(dirname -- "$p")"
    if [[ "$parent" == /var/lib/telemetry ]]; then
        plain_or_missing "parent" "$parent"
        install -d -o root -g root -m 0755 /var/lib/telemetry
    else
        mkdir -p -- "$parent"
    fi
done

plain_or_missing "drop folder" "$root"
[[ -d "$root" ]] || mkdir -m 0700 -- "$root"
chown -h "root:$group" -- "$root"
chmod 3753 -- "$root"

plain_or_missing "state folder" "$state"
[[ -d "$state" ]] || mkdir -m 0700 -- "$state"
chown -h "$user:$group" -- "$state"
chmod 0700 -- "$state"

say "Inbox drop folder: $root (root:$group, 3753). Sites make their own folder in it; nothing to set up per site."
