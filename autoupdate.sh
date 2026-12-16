#!/usr/bin/env bash
# autoupdate.sh — the unattended updater (OPS-75).
#
# install.sh copies this OUTSIDE the checkout (/usr/local/sbin/telemetry-autoupdate, or
# C:\ProgramData\telemetry\secrets\bin\autoupdate.sh) and a timer (telemetry-autoupdate.timer) or
# SYSTEM scheduled task (system-telemetry-autoupdate) runs it about hourly.
# Living outside the checkout means a broken release can't break the thing that rolls it back.
#
# Each run:
#   1. ring (TELEMETRY_UPDATE_RING in the box's .env): canary | main (default) | off
#   2. the live brakes, from Pane (OPS-158): https://pane.soyarma.net/fleet/updates.json (tailnet only),
#      {"paused": bool, "skip": ["vX.Y.Z", ...]}, set on Pane's admin page, never in this repo.
#      Paused stops every box, canaries too; a skipped tag is never taken. They can only stop an
#      update, never start one, and Pane unreachable or no file means carry on by age.
#      (AUTOUPDATE_PAUSED on main still stops every box too, until OPS-160 removes it.)
#   3. picks the newest vX.Y.Z above the installed one that isn't skipped or on this box's bad list
#   4. main ring: the newest release this box first saw SOAK_S (24 h) ago or more, whatever newer tags
#      exist, so frequent releases can't keep it waiting (Malorie, Dec 6); canary: the newest, at once
#   5. baseline: one telemetry run now, to know the box is healthy and how many lines it pushes
#   6. update.sh --auto <tag>  (signature, moved-tag and on-main checks all happen there)
#   7. health: the run succeeds, says "telemetry <tag>", and pushes no fewer lines than the baseline
#   8. unhealthy: back to the previous tag with THAT tag's own finish, and the new one goes on the
#      bad list until a newer tag appears
#   9. writes the telemetry-update heartbeat (ok, and when it last was) for Pane
#
# Env (tests and odd boxes): TELEMETRY_DIR, TELEMETRY_STATE_DIR, TELEMETRY_UPDATER_HEARTBEAT_DIR,
# TELEMETRY_REPO, TELEMETRY_DEPLOY_KEY, TELEMETRY_SOAK_S, TELEMETRY_HEALTH_WAIT_S,
# TELEMETRY_HEALTH_RETRY_S, TELEMETRY_FLEET_SETTINGS_URL (set but empty: don't read Pane's brakes),
# TELEMETRY_UNIT_DIR, TELEMETRY_LAST_RUN.
set -euo pipefail
export LC_ALL=C
umask 022

case "$(uname -s)" in
    Linux*)               OS=linux
                          DEFAULT_DIR=/opt/telemetry
                          DEFAULT_KEY=/etc/telemetry/deploy_key
                          DEFAULT_STATE=/var/lib/telemetry-update
                          DEFAULT_HB=/var/lib/telemetry/heartbeat ;;
    MINGW*|MSYS*|CYGWIN*) OS=windows
                          DEFAULT_DIR=/c/telemetry
                          DEFAULT_KEY=/c/ProgramData/telemetry/secrets/deploy_key
                          DEFAULT_STATE=/c/ProgramData/telemetry/secrets/state
                          DEFAULT_HB=/c/ProgramData/telemetry/secrets/heartbeat ;;
    *) echo "autoupdate.sh: unsupported OS $(uname -s)" >&2; exit 2 ;;
esac
INSTALL_DIR="${TELEMETRY_DIR:-$DEFAULT_DIR}"
STATE_DIR="${TELEMETRY_STATE_DIR:-$DEFAULT_STATE}"
HB_DIR="${TELEMETRY_UPDATER_HEARTBEAT_DIR:-$DEFAULT_HB}"
REPO_URL="${TELEMETRY_REPO:-git@github.com:maloriedelilah/system-telemetry.git}"
KEY="${TELEMETRY_DEPLOY_KEY:-$DEFAULT_KEY}"
SOAK_S="${TELEMETRY_SOAK_S:-86400}"
HEALTH_WAIT_S="${TELEMETRY_HEALTH_WAIT_S:-180}"
RETRY_S="${TELEMETRY_HEALTH_RETRY_S:-60}"
# Lines a release may leave out on purpose, by reason (OPS-174). Telemetry counts them where it skips and
# logs "; left out on purpose: vdisk=1 wsl=0" after its push line. Only these reasons count: one this
# updater doesn't know adds nothing (fail closed). A new kind of skip is added here and in telemetry together.
KNOWN_SKIPS=(vdisk wsl)
SERVICE_NAME="system-telemetry"
UNIT_DIR="${TELEMETRY_UNIT_DIR:-/etc/systemd/system}"
# Where a quiet unit (OPS-189) puts each run's stdout: /run, so RAM, replaced at every run.
LAST_RUN="${TELEMETRY_LAST_RUN:-/run/system-telemetry.last-run}"
PERIOD_S=7200   # the heartbeat is late when no run has finished in 2 h (the timer runs hourly)
# GitHub's published ed25519 host key (api.github.com/meta), as update.sh pins it.
GITHUB_HOST_KEY='github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl'
VER_RE='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'

GITC=(-c core.hooksPath=/dev/null -c core.fsmonitor=false -c protocol.ext.allow=never -c safe.directory="$INSTALL_DIR")
g() { git "${GITC[@]}" -C "$INSTALL_DIR" "$@"; }
gx() { git "${GITC[@]}" "$@"; }
log() { printf 'autoupdate: %s\n' "$*"; }
verkey() { printf '%s\n' "$1" | awk '{ split(substr($0, 2), p, "."); printf "%012d%012d%012d\n", p[1], p[2], p[3] }'; }
now() { date +%s; }

mkdir -p "$STATE_DIR" "$HB_DIR"
[[ "$OS" == linux ]] && chmod 700 "$STATE_DIR" && chmod 755 "$HB_DIR"

# --- the heartbeat ------------------------------------------------------------
# One check, "telemetry-update". ok=false on a failure or a rollback; last_ok moves only on a good
# run, so a box whose updater stopped running shows as late on Pane's heartbeats page.
finish_run() {   # result ok detail
    local result="$1" ok="$2" detail="$3" last_ok tmpf
    last_ok="$(cat "$STATE_DIR/last_ok" 2>/dev/null || echo 0)"
    [[ "$last_ok" =~ ^[0-9]+$ ]] || last_ok=0
    if [[ "$ok" == true ]]; then last_ok="$(now)"; printf '%s\n' "$last_ok" >"$STATE_DIR/last_ok"; fi
    tmpf="$HB_DIR/.telemetry-update.json.tmp"
    printf '{"version": 1, "checks": [{"check": "telemetry-update", "last_ok": %s, "period_s": %s, "ok": %s}]}\n' \
        "$last_ok" "$PERIOD_S" "$ok" >"$tmpf"
    mv -f "$tmpf" "$HB_DIR/telemetry-update.json"
    printf '%s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$result" "$detail" >"$STATE_DIR/autoupdate.status"
    log "$result: $detail"
    rm -rf "$STATE_DIR/autoupdate.lock"
    [[ "$ok" == true ]] && exit 0
    exit 1
}

# --- the telemetry unit follows the checkout (OPS-189) ---------------------------------------
# install.sh renders service/telemetry.service once; nothing refreshed it after. This runner does,
# from the checked-out release's own template: at the start of each run, after an update, and after
# a rollback. It's this runner's job and not update.sh's because only a runner that reads $LAST_RUN
# may put a quiet unit in place; an older runner, finding nothing in the journal, would roll back
# a healthy release. A rollback to a release without the quiet settings puts the old unit back.
# Linux only, only where install.sh put a unit, never through a symlink, only a unit systemd
# accepts, by rename. Never fatal: a unit left as it was still runs.
sync_unit() {   # why (for the log)
    [[ "$OS" == linux ]] || return 0
    local src="$INSTALL_DIR/service/telemetry.service" dst="$UNIT_DIR/${SERVICE_NAME}.service" user d tmp
    [[ -f "$src" && -f "$dst" && ! -L "$dst" ]] || return 0
    # The run user stays what install.sh chose; it's read back from the installed unit.
    user="$(sed -n 's/^User=//p' "$dst" | tail -n 1)"
    if [[ ! "$user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
        log "the installed unit's User= isn't a plain user name ('${user:0:40}'); the unit is left as it is"
        return 0
    fi
    d="$(mktemp -d)"
    sed -e "s#__INSTALL_DIR__#$INSTALL_DIR#g" -e "s#__RUN_USER__#$user#g" "$src" >"$d/${SERVICE_NAME}.service" || { rm -rf "$d"; return 0; }
    if cmp -s "$d/${SERVICE_NAME}.service" "$dst"; then rm -rf "$d"; return 0; fi
    # systemd-analyze exits 0 on a setting it can't parse ("..., ignoring"), so any complaint about
    # this file counts as a failure, not only the exit code.
    if command -v systemd-analyze >/dev/null 2>&1; then
        if ! systemd-analyze verify "$d/${SERVICE_NAME}.service" >"$d/verify" 2>&1 \
           || grep -qF "$d/${SERVICE_NAME}.service" "$d/verify" || grep -q "^${SERVICE_NAME}.service:" "$d/verify"; then
            log "this release's telemetry.service doesn't verify ($(head -n 1 "$d/verify" | cut -c1-160)); the unit is left as it is"
            rm -rf "$d"; return 0
        fi
    fi
    tmp="$UNIT_DIR/.${SERVICE_NAME}.service.new.$$"
    if cp -f "$d/${SERVICE_NAME}.service" "$tmp" && chmod 0644 "$tmp" \
       && { [[ "$(id -u)" != 0 ]] || chown root:root "$tmp"; } && mv -f "$tmp" "$dst"; then
        systemctl daemon-reload >/dev/null 2>&1 || true
        log "telemetry unit refreshed from the checkout ($1)"
    else
        rm -f "$tmp"
        log "the telemetry unit wasn't refreshed ($1); the installed one keeps working, and the next run tries again"
    fi
    rm -rf "$d"
    return 0
}

# --- one run at a time ---------------------------------------------------------------------
# When the box booted, in epoch seconds ("" when unknown). TELEMETRY_BOOT_TIME is for the tests.
boot_time() {
    local bt="${TELEMETRY_BOOT_TIME:-}"
    [[ -n "$bt" ]] || bt="$(awk '$1 == "btime" { print $2; exit }' /proc/stat 2>/dev/null || true)"
    [[ "$bt" =~ ^[0-9]+$ ]] && printf '%s\n' "$bt"
    return 0
}
# A lock made before this boot belongs to a run the reboot killed (OPS-185): no run holds it now.
lock_before_boot() {
    local bt lt
    bt="$(boot_time)"; [[ -n "$bt" ]] || return 1
    lt="$(stat -c %Y "$STATE_DIR/autoupdate.lock" 2>/dev/null || true)"
    [[ "$lt" =~ ^[0-9]+$ ]] && (( lt < bt ))
}
if ! mkdir "$STATE_DIR/autoupdate.lock" 2>/dev/null; then
    # A run killed mid-way leaves the lock. One made before this boot, or older than 3 h, is taken over.
    if lock_before_boot || [[ -n "$(find "$STATE_DIR/autoupdate.lock" -maxdepth 0 -mmin +180 2>/dev/null)" ]]; then
        rm -rf "$STATE_DIR/autoupdate.lock"; mkdir "$STATE_DIR/autoupdate.lock"
    else
        log "another run holds the lock; skipping"
        exit 0
    fi
fi

# Before anything that can end the run, ring off included: a box that updates only by hand still
# gets its own release's unit.
sync_unit "this run's start"

# --- ring ----------------------------------------------------------------------------------
# Read with grep, never sourced: .env belongs to the run user, so only these exact values count.
ring="$(grep -E '^TELEMETRY_UPDATE_RING=(canary|main|off)[[:space:]]*$' "$INSTALL_DIR/.env" 2>/dev/null | tail -n 1 | sed 's/^[^=]*=//; s/[[:space:]]*$//' || true)"
ring="${ring:-main}"
[[ "$ring" == off ]] && finish_run off true "TELEMETRY_UPDATE_RING=off: this box updates only by hand"

[[ -d "$INSTALL_DIR/.git" ]] || finish_run failed false "no git checkout at $INSTALL_DIR: run ./update.sh by hand once"
current="$(g describe --tags --exact-match HEAD 2>/dev/null || true)"
[[ "$current" =~ $VER_RE ]] || finish_run failed false "the checkout isn't on a release tag (${current:-none}): run ./update.sh by hand"

# --- the live brakes on Pane (OPS-158) -------------------------------------------------------
# Malorie: live settings live outside code, so pausing a rollout needs no PR, review or deploy.
# Pane's admin site serves the file at https://pane.soyarma.net, a name for pane's tailnet address
# (Malorie, Dec 5: the admin site owns the settings and serves them, OPS-165). A box with Pane off
# (no PANE_URL) doesn't read it. https, so a box on the tailnet knows it's Pane answering. The
# file can only stop updates (pause, skip): every release still has to pass update.sh's signature
# check, so a spoofed file can delay an update but never install one.
fleet_dir="$(mktemp -d)"
# A pause exits here, before the trap further down, so this one cleans up after it.
trap 'rm -rf "$fleet_dir" "$STATE_DIR/autoupdate.lock"' EXIT
: >"$fleet_dir/skip"
fleet_paused=false
if [[ -n "${TELEMETRY_FLEET_SETTINGS_URL+set}" ]]; then
    fleet_url="$TELEMETRY_FLEET_SETTINGS_URL"
elif grep -qE '^PANE_URL=[^[:space:]]' "$INSTALL_DIR/.env" 2>/dev/null; then
    fleet_url="https://pane.soyarma.net/fleet/updates.json"
else
    fleet_url=""
fi
if [[ -n "$fleet_url" ]]; then
    # Linux: never the venv. This runs as root, and the run user owns the venv, whose .pth files
    # run even under -I (Errata, OPS-158; update.sh's pip uses runuser for the same reason). The
    # system Python, root-owned, with -S so no site directory loads. Windows: the service and the
    # venv are SYSTEM's, which no lesser user can write.
    fleet_flags=(-I -S)
    if [[ "$OS" == windows ]]; then
        fleet_py="$INSTALL_DIR/venv/Scripts/python.exe"
        [[ -x "$fleet_py" ]] || fleet_py="$(command -v python3 || true)"
    else
        fleet_py=/usr/bin/python3
        fleet_real="$(readlink -f "$fleet_py" 2>/dev/null || true)"
        if [[ ! -x "$fleet_real" || "$(stat -c %u "$fleet_real" 2>/dev/null)" != 0 \
              || -n "$(find "$fleet_real" -maxdepth 0 -perm /022 2>/dev/null)" ]]; then
            fleet_py=""
        fi
    fi
    if ! curl -q -fsS --proto '=http,https' --max-time 3 --max-filesize 4096 -o "$fleet_dir/updates.json" "$fleet_url" 2>"$fleet_dir/err"; then
        log "Pane's update settings weren't read ($(tr '\n' ' ' <"$fleet_dir/err" | cut -c1-120)); carrying on by age"
    elif [[ -z "$fleet_py" ]]; then
        log "no root-owned /usr/bin/python3 to read Pane's update settings with; carrying on by age"
    elif ! "$fleet_py" "${fleet_flags[@]}" -c '
import json, re, sys
ver = re.compile(r"v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")
def pairs(kv):
    keys = [k for k, _ in kv]
    if len(keys) != len(set(keys)):
        raise ValueError("a key appears twice")
    return dict(kv)
raw = open(sys.argv[1], "rb").read()
if len(raw) > 4096:
    raise ValueError("bigger than 4 KiB")
d = json.loads(raw.decode("utf-8"), object_pairs_hook=pairs)
if not isinstance(d, dict) or set(d) - {"paused", "skip"}:
    raise ValueError("keys must be paused and skip")
paused, skip = d.get("paused", False), d.get("skip", [])
if not isinstance(paused, bool):
    raise ValueError("paused must be true or false")
if not isinstance(skip, list) or len(skip) > 64 or not all(isinstance(t, str) and ver.fullmatch(t) for t in skip):
    raise ValueError("skip must be a list of up to 64 vX.Y.Z tags")
open(sys.argv[2], "w", newline="\n").write("".join(t + "\n" for t in skip))
sys.stdout.write("true" if paused else "false")
' "$fleet_dir/updates.json" "$fleet_dir/skip" >"$fleet_dir/paused" 2>"$fleet_dir/err"; then
        : >"$fleet_dir/skip"
        log "!!! Pane's update settings were refused. Did: read $fleet_url. Expected: {\"paused\": true|false, \"skip\": [\"vX.Y.Z\", ...]}. Got: $(tail -n 1 "$fleet_dir/err" | cut -c1-120). Next: fix it on Pane's admin page; carrying on by age meanwhile."
    else
        # Stripped anyway: Windows' Python ends lines with \r\n, and only an exact "true" pauses.
        fleet_paused="$(tr -d '\r\n[:space:]' <"$fleet_dir/paused")"
        sed -i 's/\r$//' "$fleet_dir/skip"
    fi
fi
[[ "$fleet_paused" == true ]] && finish_run paused true "paused on Pane; staying at $current"

# --- what GitHub has -----------------------------------------------------------------------
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp" "$fleet_dir" "$STATE_DIR/autoupdate.lock"' EXIT
case "$REPO_URL" in
    git@*|ssh://*)
        [[ -r "$KEY" ]] || finish_run failed false "no deploy key at $KEY"
        printf '%s\n' "$GITHUB_HOST_KEY" >"$tmp/known_hosts"
        export GIT_SSH_COMMAND="ssh -F /dev/null -i \"$KEY\" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o GlobalKnownHostsFile=/dev/null -o UserKnownHostsFile=\"$tmp/known_hosts\""
        ;;
esac
peek="$STATE_DIR/peek.git"
[[ -d "$peek" ]] || gx init -q --bare "$peek"
if ! gx -C "$peek" fetch -q --depth=1 "$REPO_URL" +refs/heads/main:refs/heads/main 2>"$tmp/err"; then
    finish_run failed false "could not read main: $(tr '\n' ' ' <"$tmp/err" | cut -c1-200)"
fi
# The pause stops every box, canaries too (Errata).
if gx -C "$peek" cat-file -e main:AUTOUPDATE_PAUSED 2>/dev/null; then
    finish_run paused true "AUTOUPDATE_PAUSED is on main; staying at $current"
fi
if ! tags="$(gx ls-remote --tags --refs "$REPO_URL" 'v*' 2>"$tmp/err")"; then
    finish_run failed false "could not list the releases: $(tr '\n' ' ' <"$tmp/err" | cut -c1-200)"
fi
touch "$STATE_DIR/bad" "$STATE_DIR/runner-seen"
candidate="" skipped="" ripening="" ripening_seen=0
best="$(verkey "$current")" ripening_best="$best"
while read -r t; do
    [[ "$t" =~ $VER_RE ]] || continue
    # First sight of every newer tag is recorded, so the soak counts from when this box saw it.
    awk -v t="$t" '$1 == t { f = 1 } END { exit !f }' "$STATE_DIR/runner-seen" || printf '%s %s\n' "$t" "$(now)" >>"$STATE_DIR/runner-seen"
    grep -qxF "$t" "$STATE_DIR/bad" && continue
    k="$(verkey "$t")"
    if grep -qxF "$t" "$fleet_dir/skip"; then
        [[ "$k" > "$best" ]] && skipped="${skipped:+$skipped, }$t"
        continue
    fi
    # The main ring goes by age (OPS-158): a tag it hasn't had SOAK_S yet is noted, never waited on, so
    # an older release that has soaked is still taken (Malorie, Dec 6).
    if [[ "$ring" == main ]]; then
        seen="$(awk -v t="$t" '$1 == t { print $2; exit }' "$STATE_DIR/runner-seen")"
        if (( $(now) - seen < SOAK_S )); then
            [[ "$k" > "$ripening_best" ]] && { ripening_best="$k"; ripening="$t"; ripening_seen="$seen"; }
            continue
        fi
    fi
    [[ "$k" > "$best" ]] && { best="$k"; candidate="$t"; }
done < <(printf '%s\n' "$tags" | awk '$2 ~ /^refs\/tags\/v[0-9]/ { sub(/^refs\/tags\//, "", $2); print $2 }')
soaks_until() { date -u -d "@$(($1 + SOAK_S))" +%Y-%m-%dT%H:%MZ 2>/dev/null || echo "$(($1 + SOAK_S))"; }
if [[ -z "$candidate" ]]; then
    [[ -n "$ripening" ]] && finish_run waiting true "$ripening soaks until $(soaks_until "$ripening_seen"); staying at $current${skipped:+ ($skipped skipped on Pane)}"
    finish_run current true "at $current, the newest release this box takes${skipped:+ ($skipped skipped on Pane)}"
fi
[[ -n "$ripening" && "$ripening_best" > "$best" ]] && log "$ripening soaks until $(soaks_until "$ripening_seen"); taking $candidate, which has soaked, meanwhile"

# --- health: one telemetry run, its exit, its version line and its line count ---------------
# Prints "<lines pushed> <lines left out on purpose>"; fails when the run didn't succeed or wasn't $1 (an
# empty $1 skips the version check). A release from before OPS-174 says nothing about skips: 0.
health() {   # want_version
    local want="$1" out res n line skipped
    if [[ "$OS" == linux ]]; then
        local since mark; since="$(date '+%Y-%m-%d %H:%M:%S')"
        # The last-run file is compared with this mark at full precision: a whole-second "since"
        # would let a run from the same second (the baseline's, just before an update) stand in.
        mark="$(mktemp)"
        sleep 1
        timeout "$HEALTH_WAIT_S" systemctl start "${SERVICE_NAME}.service" >/dev/null 2>&1 || true
        res="$(systemctl show -p Result --value "${SERVICE_NAME}.service" 2>/dev/null || true)"
        out="$(journalctl -u "${SERVICE_NAME}.service" --since "$since" -o cat --no-pager 2>/dev/null || true)"
        # A quiet unit (OPS-189) puts the run's stdout in $LAST_RUN, not the journal. Only a file
        # written after the mark counts, so an earlier run can't stand in (Errata L1).
        if [[ -f "$LAST_RUN" && ! -L "$LAST_RUN" && -n "$(find "$LAST_RUN" -maxdepth 0 -newer "$mark" 2>/dev/null)" ]]; then
            out+=$'\n'"$(head -c 65536 "$LAST_RUN")"
        fi
        rm -f "$mark"
        [[ "$res" == success ]] || { echo "the run's Result is ${res:-unknown}"; return 1; }
    else
        # Windows: one telemetry cycle in the foreground (--once), as SYSTEM like the NSSM service
        # and with the same .env, so it runs once and exits. Its own output and exit code are the evidence: no service log to tail, so
        # NSSM's log rotation and the old process's last lines can't confuse it (Errata B2, L1).
        local py="$INSTALL_DIR/venv/Scripts/python.exe" rc=0
        # --once (this release on) runs one cycle whatever LOOP_INTERVAL says; the blank variable is
        # a second guard, in case Git Bash passes it through.
        out="$(cd "$INSTALL_DIR" && LOOP_INTERVAL="" timeout "$HEALTH_WAIT_S" "$py" -m telemetry --once 2>&1 | tr -d '\r')" || rc=$?
        (( rc == 0 )) || { echo "the run exited $rc"; return 1; }
    fi
    if [[ -n "$want" ]] && ! grep -qxF "telemetry $want" <<<"$out"; then
        echo "the run didn't say 'telemetry $want'"; return 1
    fi
    # Only push lines after the version line count: an earlier run's line can't stand in (Errata L1).
    if [[ -n "$want" ]]; then out="$(awk -v v="telemetry $want" 'f; $0 == v { f = 1 }' <<<"$out")"; fi
    line="$(grep -E '^Pane: pushed [0-9]+ lines' <<<"$out" | tail -n 1)"
    n="$(awk '{ print $3 }' <<<"$line")"
    [[ -n "$n" ]] || { echo "the run pushed nothing to Pane"; return 1; }
    skipped=0
    if [[ "$line" == *"; left out on purpose: "* ]]; then
        local pair k v known
        for pair in ${line##*; left out on purpose: }; do
            k="${pair%%=*}"; v="${pair#*=}"
            [[ "$pair" == *=* && "$v" =~ ^[0-9]{1,6}$ ]] || continue
            for known in "${KNOWN_SKIPS[@]}"; do
                [[ "$k" == "$known" ]] && skipped=$((skipped + 10#$v))
            done
        done
    fi
    echo "$n $skipped"
}

# Baseline first: an unhealthy box isn't updated (nothing to compare with), and the count it pushes
# now is the bar the new release has to meet. Releases before VERSION files (v1.8.0 and older)
# print no version line, so the baseline skips that part for them.
base_want="$current"
# A VERSION that doesn't match the checked-out tag is left from a release that writes one, after a
# move back to one that doesn't (v1.8.0 and older): drop it, it would fail every baseline (Errata L2).
if [[ -f "$INSTALL_DIR/VERSION" && "$(cat "$INSTALL_DIR/VERSION")" != "$current" ]]; then
    rm -f "$INSTALL_DIR/VERSION"
fi
[[ -f "$INSTALL_DIR/VERSION" ]] || base_want=""
if ! base_h="$(health "$base_want")"; then
    finish_run waiting false "the box isn't healthy before updating ($base_h); staying at $current"
fi
read -r base base_skipped <<<"$base_h"

log "updating $current -> $candidate (ring $ring, baseline $base lines)"
upd_failed=""
if ! bash "$INSTALL_DIR/update.sh" --auto "$candidate" >"$STATE_DIR/last-update.log" 2>&1; then
    # tr drops NULs: on Windows, NSSM writes UTF-16 into this log, and grep would answer "Binary file
    # matches" instead of the line (OPS-161). -a reads it as text either way.
    first_err="$(tr -d '\000\r' <"$STATE_DIR/last-update.log" | sed 's/\x1b\[[0-9;]*m//g' | grep -a -m1 '^!!!' | cut -c1-200)"
    now_at="$(g describe --tags --exact-match HEAD 2>/dev/null || true)"
    if [[ "$now_at" == "$current" ]]; then
        finish_run failed false "update.sh refused or failed before changing anything: $first_err (log: $STATE_DIR/last-update.log)"
    fi
    # It failed after the checkout moved (pip, or the service didn't come back). A health run of
    # our own could still pass on the new code while the service is down or on the old code, so
    # this is unhealthy as it stands: roll back (Errata, OPS-75 L5).
    upd_failed="update.sh failed after checking out $candidate: ${first_err:-no reason given}"
fi

# The new release's unit, before its health is checked, so the check runs what the box will run.
[[ -n "$upd_failed" ]] || sync_unit "after the update to $candidate"

# Healthy: the run succeeds, names $candidate, and pushes no fewer lines than the baseline. One
# retry a minute later before rolling back: a Pane blip between the two checks shouldn't cost a
# good release (Errata L3). The baseline already showed this box reaches Pane.
reason="$upd_failed"
for attempt in 1 2; do
    [[ -z "$upd_failed" ]] || break
    if after_h="$(health "$candidate")"; then
        read -r after after_skipped <<<"$after_h"
        # Lines the new release leaves out on purpose that the old one didn't (OPS-174, Errata): counted
        # against the baseline's own skips, so a box already leaving one out can't lose a real line on
        # that stale count. A release that declares more than half the baseline as skipped is suspect.
        declared=$((after_skipped - base_skipped))
        if (( declared * 2 > base )); then
            reason="it declared $declared more lines left out on purpose, over half the $base before (suspect)"
        elif (( after + declared >= base )); then
            if (( declared > 0 )); then
                finish_run updated true "$current -> $candidate ($after lines, $declared more left out on purpose; baseline $base)"
            fi
            finish_run updated true "$current -> $candidate ($after lines, baseline $base)"
        elif (( declared > 0 )); then
            reason="it pushed $after lines and declared $declared more left out on purpose, fewer than the $base before"
        else
            reason="it pushed $after lines, fewer than the $base before"
        fi
    else
        reason="$after_h"
    fi
    if [[ "$attempt" == 1 ]]; then
        log "the check after $candidate failed ($reason); checking again in ${RETRY_S}s"
        sleep "$RETRY_S"
    fi
done

# --- rollback, with the previous release's own finish ---------------------------------------
log "unhealthy after $candidate: $reason; rolling back to $current"
printf '%s\n' "$candidate" >>"$STATE_DIR/bad"
rm -f "$INSTALL_DIR/VERSION"   # the old finish writes it again if it knows how (Errata L2)
if g checkout -q --force "refs/tags/$current" 2>"$tmp/err" \
   && bash "$INSTALL_DIR/update.sh" --finish "$current" >>"$STATE_DIR/last-update.log" 2>&1; then
    sync_unit "after the rollback to $current"
    finish_run rolled_back false "$candidate was unhealthy ($reason); back at $current, and $candidate is skipped until a newer release"
fi
finish_run failed false "$candidate was unhealthy ($reason) and the rollback to $current failed: $(tr '\n' ' ' <"$tmp/err" | cut -c1-200) (log: $STATE_DIR/last-update.log)"
