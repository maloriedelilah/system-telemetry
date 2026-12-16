#!/usr/bin/env bash
# tests/test_autoupdate.sh — the unattended updater (OPS-75) against a local "GitHub", with signed
# tags, a trusted signers file, and fake systemctl/journalctl standing in for the telemetry run.
# Needs root (update.sh refuses to run without it on Linux). CI: sudo bash tests/test_autoupdate.sh
set -Eeuo pipefail
cd "$(dirname "$0")/.."
SRC="$PWD"
FAILS=0; CHECKS=0
fail() { printf '!!! %s\n    %s\n' "$1" "$2" >&2; FAILS=$((FAILS + 1)); }
check() { local name="$1"; shift; if "$@"; then CHECKS=$((CHECKS + 1)); else fail "$name" "ran: $*"; fi; }
has() { grep -q -- "$1" "$out"; }

if [ "$(id -u)" != 0 ]; then echo "test_autoupdate.sh needs root: sudo bash tests/test_autoupdate.sh" >&2; exit 1; fi
work="$(mktemp -d)"; out="$(mktemp)"
trap 'rm -rf "$work" "$out"' EXIT
export GIT_CONFIG_GLOBAL="$work/gitconfig" GIT_CONFIG_NOSYSTEM=1
: >"$GIT_CONFIG_GLOBAL"
G=(git -c user.name=test -c user.email=test@example.invalid -c init.defaultBranch=main)
S=("${G[@]}" -c gpg.format=ssh -c gpg.ssh.program=ssh-keygen -c user.signingkey="$work/key")
ssh-keygen -q -t ed25519 -N '' -C release -f "$work/key"
printf 'malorie namespaces="git" %s\n' "$(cat "$work/key.pub")" >"$work/allowed_signers"
chmod 644 "$work/allowed_signers"

# "GitHub": v1.0.0 is this checkout's update.sh; each release changes release.txt.
origin="$work/origin"
mkdir -p "$origin/telemetry"
cp "$SRC/update.sh" "$SRC/.gitignore" "$SRC/requirements.txt" "$origin/"
printf '"""fixture"""\n' >"$origin/telemetry/__init__.py"
release() {   # version [unsigned]
    printf 'release %s\n' "$1" >"$origin/release.txt"
    "${G[@]}" -C "$origin" add -A
    "${G[@]}" -C "$origin" commit -qm "v$1"
    if [ "${2:-}" = unsigned ]; then "${G[@]}" -C "$origin" tag -a "v$1" -m "v$1"; else "${S[@]}" -C "$origin" tag -s "v$1" -m "v$1"; fi
}
main_file() {   # name [content]: put a file on main (or remove it with content "-")
    if [ "${2:-}" = - ]; then rm -f "$origin/$1"; else printf '%s\n' "${2:-}" >"$origin/$1"; fi
    "${G[@]}" -C "$origin" add -A
    "${G[@]}" -C "$origin" commit -qm "$1" --allow-empty
}
"${G[@]}" -C "$origin" init -q
release 1.0.0

export TELEMETRY_REPO="$origin" TELEMETRY_SKIP_SERVICE=1
export TELEMETRY_STATE_DIR="$work/state" TELEMETRY_ALLOWED_SIGNERS="$work/allowed_signers"
export TELEMETRY_UPDATER_HEARTBEAT_DIR="$work/hb" TELEMETRY_HEALTH_WAIT_S=10 TELEMETRY_HEALTH_RETRY_S=0
# Pane's brakes (OPS-158) are off until their own section turns them on.
export TELEMETRY_FLEET_SETTINGS_URL=""

# The box: a checkout at v1.0.0, put there by update.sh itself (so it's verified and has VERSION).
box="$work/box"
"${G[@]}" clone -q "$origin" "$box"
"${G[@]}" -C "$box" checkout -q v1.0.0
bash "$box/update.sh" --finish v1.0.0 >"$out" 2>&1
printf 'PANE_URL=http://pane:8427\n' >"$box/.env"
export TELEMETRY_DIR="$box"
at() { git -c safe.directory="$box" -C "$box" describe --tags --exact-match HEAD 2>/dev/null; }
ring() { sed -i '/^TELEMETRY_UPDATE_RING=/d' "$box/.env"; [ -z "${1:-}" ] || printf 'TELEMETRY_UPDATE_RING=%s\n' "$1" >>"$box/.env"; }
hb_ok() { grep -q "\"ok\": $1" "$work/hb/telemetry-update.json"; }

# Fake systemd: a "run" prints the checkout's VERSION and pushes $FAKE_LINES (default 9), and
# Result is $FAKE_RESULT (default success). $FAKE_NEW_LINES / $FAKE_NEW_RESULT apply once the
# box is past v1.0.0, so a bad release can be told from a good baseline.
mkdir -p "$work/bin"
cat >"$work/bin/systemctl" <<'EOF'
#!/bin/bash
v="$(cat "$TELEMETRY_DIR/VERSION" 2>/dev/null || echo unknown)"
echo "std $1 $v" >>"$FAKE_JOURNAL.calls"   # proves which fake answered (a fake that isn't called can't fail)
lines="${FAKE_LINES:-9}"; result="${FAKE_RESULT:-success}"; skips="${FAKE_SKIPS:-}"
if [ "$v" != v1.0.0 ] && [ "$v" != "${FAKE_GOOD:-v1.0.0}" ]; then
    lines="${FAKE_NEW_LINES:-$lines}"; result="${FAKE_NEW_RESULT:-$result}"; skips="${FAKE_NEW_SKIPS-$skips}"
fi
# A quiet unit (OPS-189) sends a run's stdout to $TELEMETRY_LAST_RUN, as systemd would, and the journal
# gets nothing. Which one happens depends on the unit actually installed, so a check proves the updater
# put it there. FAKE_NOOP_START: the run writes nothing anywhere.
quiet=0
grep -q '^StandardOutput=truncate:' "${TELEMETRY_UNIT_DIR:-/nonexistent}/system-telemetry.service" 2>/dev/null && quiet=1
case "$1" in
    start) msg="$(printf 'telemetry %s\nPane: pushed %s lines for box (204)%s' "$v" "$lines" "${skips:+; left out on purpose: $skips}")"
           if [ -n "${FAKE_NOOP_START:-}" ]; then :
           elif [ -n "${FAKE_LINK_LAST_RUN:-}" ]; then   # a fresh symlink to a fresh file
               printf '%s\n' "$msg" >"$FAKE_LINK_LAST_RUN"; ln -sfn "$FAKE_LINK_LAST_RUN" "$TELEMETRY_LAST_RUN"; : >"$FAKE_JOURNAL"
           elif [ "$quiet" = 1 ]; then printf '%s\n' "$msg" >"$TELEMETRY_LAST_RUN"; : >"$FAKE_JOURNAL"
           else printf '%s\n' "$msg" >"$FAKE_JOURNAL"; fi
           printf '%s\n' "$result" >"$FAKE_JOURNAL.result" ;;
    show)  cat "$FAKE_JOURNAL.result" 2>/dev/null || echo success ;;
esac
exit 0
EOF
cat >"$work/bin/journalctl" <<'EOF'
#!/bin/bash
cat "$FAKE_JOURNAL" 2>/dev/null
EOF
chmod +x "$work/bin/systemctl" "$work/bin/journalctl"
cp "$work/bin/systemctl" "$work/systemctl.std"   # sections that swap in their own fake put this one back
export PATH="$work/bin:$PATH" FAKE_JOURNAL="$work/journal"
run() { bash "$SRC/autoupdate.sh" >"$out" 2>&1; }

echo "== autoupdate: ring off never moves"
ring off; release 1.1.0
run || fail "ring off failed" "$(tail -n 5 "$out")"
check "it says off" has 'autoupdate: off'
check "still v1.0.0" test "$(at)" = v1.0.0
check "the heartbeat is ok" hb_ok true

echo "== autoupdate: the main ring goes by age: a new tag soaks 24 h, with no PROMOTED needed (OPS-158)"
ring
run || fail "a soaking wait failed" "$(tail -n 5 "$out")"
check "a new tag soaks 24 h first" has 'v1.1.0 soaks until'
check "nothing about PROMOTED" bash -c '! grep -q PROMOTED "$1"' _ "$out"
check "still v1.0.0" test "$(at)" = v1.0.0
main_file PROMOTED v0.0.1
run || fail "a soaking wait failed" "$(tail -n 5 "$out")"
check "a PROMOTED file on main is ignored" has 'v1.1.0 soaks until'
main_file PROMOTED -

echo "== autoupdate: the pause file stops every ring"
main_file AUTOUPDATE_PAUSED
TELEMETRY_SOAK_S=0 run || fail "paused failed" "$(tail -n 5 "$out")"
check "main pauses" has 'autoupdate: paused'
ring canary
run || true
check "canaries pause too" has 'autoupdate: paused'
check "still v1.0.0" test "$(at)" = v1.0.0
main_file AUTOUPDATE_PAUSED -

echo "== autoupdate: after the soak, a promoted, signed, healthy release installs"
ring
TELEMETRY_SOAK_S=0 run || fail "the update failed" "$(tail -n 8 "$out")"
check "it says updated" has 'autoupdate: updated: v1.0.0 -> v1.1.0 (9 lines, baseline 9)'
check "at v1.1.0" test "$(at)" = v1.1.0
check "VERSION says v1.1.0" test "$(cat "$box/VERSION")" = v1.1.0
check "the heartbeat is ok" hb_ok true
check "the heartbeat file has telemetry's shape" grep -q '"check": "telemetry-update"' "$work/hb/telemetry-update.json"
run || fail "a current run failed" "$(tail -n 5 "$out")"
check "then it's current" has 'autoupdate: current: at v1.1.0'

echo "== autoupdate: the main ring takes the newest release that has soaked, whatever is newer (Malorie, Dec 6)"
release 1.1.5
run || fail "a soaking wait failed" "$(tail -n 5 "$out")"
check "v1.1.5 soaks first" has 'v1.1.5 soaks until'
# 25 h pass for v1.1.5; then v1.1.7 is tagged, newer but just seen.
awk -v t=v1.1.5 -v at="$(( $(date +%s) - 90000 ))" '$1 == t { $2 = at } { print }' "$work/state/runner-seen" >"$work/rs" && mv "$work/rs" "$work/state/runner-seen"
release 1.1.7
FAKE_GOOD=v1.1.5 run || fail "taking the soaked release failed" "$(tail -n 8 "$out")"
check "a newer tag doesn't hold back one that has soaked" has 'updated: v1.1.0 -> v1.1.5'
check "and the newer one is named as still soaking" has 'v1.1.7 soaks until .*taking v1.1.5'
check "at v1.1.5" test "$(at)" = v1.1.5
run || fail "a soaking wait failed" "$(tail -n 5 "$out")"
check "then it waits for v1.1.7 by its own clock" has 'autoupdate: waiting: v1.1.7 soaks until'

echo "== autoupdate: a canary takes a release at once, no PROMOTED needed"
ring canary; release 1.2.0
FAKE_GOOD=v1.2.0 run || fail "the canary update failed" "$(tail -n 8 "$out")"
check "the canary updated" has 'updated: v1.1.5 -> v1.2.0'
check "at v1.2.0" test "$(at)" = v1.2.0

echo "== autoupdate: a release that pushes fewer lines is rolled back with the old finish"
release 1.3.0
FAKE_GOOD=v1.2.0 FAKE_NEW_LINES=5 run && fail "an unhealthy release was kept" "" || CHECKS=$((CHECKS + 1))
check "it says rolled back" has 'autoupdate: rolled_back: v1.3.0 was unhealthy (it pushed 5 lines, fewer than the 9 before)'
check "back at v1.2.0" test "$(at)" = v1.2.0
check "VERSION is back too (the old finish ran)" test "$(cat "$box/VERSION")" = v1.2.0
check "v1.3.0 is on the bad list" grep -qx v1.3.0 "$work/state/bad"
check "the heartbeat says not ok" hb_ok false
FAKE_GOOD=v1.2.0 run || fail "a run after the rollback failed" "$(tail -n 5 "$out")"
check "the bad release is skipped next time" has 'autoupdate: current: at v1.2.0'
check "and the heartbeat is ok again" hb_ok true

echo "== autoupdate: a failed run (Result) is rolled back too"
release 1.4.0
FAKE_GOOD=v1.2.0 FAKE_NEW_RESULT=exit-code run && fail "a failing release was kept" "" || CHECKS=$((CHECKS + 1))
check "it names the Result" has "the run's Result is exit-code"
check "back at v1.2.0" test "$(at)" = v1.2.0

echo "== autoupdate: update.sh refusing (unsigned tag) changes nothing and isn't marked bad"
release 1.5.0 unsigned
FAKE_GOOD=v1.2.0 run && fail "an unsigned tag was reported fine" "" || CHECKS=$((CHECKS + 1))
check "it says update.sh refused" has "autoupdate: failed: update.sh refused or failed before changing anything: !!! v1.5.0 isn't signed"
check "still v1.2.0" test "$(at)" = v1.2.0
check "not on the bad list (it tries again, and keeps saying so)" bash -c '! grep -qx v1.5.0 "$1"' _ "$work/state/bad"
check "the heartbeat says not ok" hb_ok false

echo "== autoupdate: an unhealthy box isn't updated at all"
"${G[@]}" -C "$origin" tag -d v1.5.0 >/dev/null; release 1.6.0
FAKE_RESULT=exit-code run && fail "an unhealthy box was updated" "" || CHECKS=$((CHECKS + 1))
check "it says the baseline failed" has "isn't healthy before updating"
check "still v1.2.0" test "$(at)" = v1.2.0

echo "== autoupdate: a stale VERSION (from a release that writes one) is dropped, not trusted (Errata L2)"
printf 'v9.9.9\n' >"$box/VERSION"
FAKE_RESULT=success run || true
check "the stale VERSION is gone or rewritten" bash -c '! grep -qx v9.9.9 "$1/VERSION" 2>/dev/null' _ "$box"
check "and the baseline didn't fail on it" bash -c '! grep -q "isn.t healthy before updating" "$1"' _ "$out"

echo "== autoupdate: only push lines after the version line count (Errata L1)"
release 1.7.0
cat >"$work/bin/systemctl" <<'EOF'
#!/bin/bash
v="$(cat "$TELEMETRY_DIR/VERSION" 2>/dev/null || echo unknown)"
case "$1" in
    start) if [ "$v" = v1.7.0 ]; then
               printf 'Pane: pushed 9 lines for box (204)\ntelemetry %s\ncycle error\n' "$v" >"$FAKE_JOURNAL"
           else
               printf 'telemetry %s\nPane: pushed 9 lines for box (204)\n' "$v" >"$FAKE_JOURNAL"
           fi ;;
    show)  echo success ;;
esac
EOF
FAKE_GOOD=v1.2.0 run && fail "an old push line stood in for the new release" "" || CHECKS=$((CHECKS + 1))
check "a push before the version line doesn't count" has 'v1.7.0 was unhealthy (the run pushed nothing to Pane)'
check "back at the previous release" bash -c '[ "$(git -c safe.directory="$1" -C "$1" describe --tags --exact-match HEAD)" != v1.7.0 ]' _ "$box"

echo "== autoupdate: a failed first check is retried once before rolling back (Errata L3)"
release 1.8.0
cat >"$work/bin/systemctl" <<'EOF'
#!/bin/bash
v="$(cat "$TELEMETRY_DIR/VERSION" 2>/dev/null || echo unknown)"
n=9
if [ "$v" = v1.8.0 ] && [ ! -e "$FAKE_JOURNAL.blipped" ]; then n=0; touch "$FAKE_JOURNAL.blipped"; fi
case "$1" in
    start) if [ "$n" = 0 ]; then printf 'telemetry %s\nPane unreachable\n' "$v"; else printf 'telemetry %s\nPane: pushed %s lines for box (204)\n' "$v" "$n"; fi >"$FAKE_JOURNAL" ;;
    show)  echo success ;;
esac
EOF
run || fail "a blip cost a good release" "$(tail -n 6 "$out")"
check "it says it checks again" has 'checking again in 0s'
check "and keeps the release" has 'updated: .* -> v1.8.0'
cp "$work/systemctl.std" "$work/bin/systemctl"   # put the shared fake back: later sections must not run against this one

echo "== autoupdate: update.sh failing after the checkout moved is rolled back, not trusted (Errata L5)"
cp "$origin/update.sh" "$work/update.sh.real"
# NSSM's UTF-16 output first (NUL bytes, as on Windows), so the reason must still be found (OPS-161).
sed -i 's|^if \[\[ "\${1:-}" == "--finish" \]\]; then$|[ "${1:-}" = --finish ] \&\& { printf "S\\0E\\0R\\0V\\0I\\0C\\0E\\0\\n\\0" >\&2; echo "!!! the service did not come back (test)" >\&2; exit 1; }\n\&|' "$origin/update.sh"
grep -q 'the service did not come back' "$origin/update.sh" || fail "the test couldn't break finish" "update.sh's --finish dispatch line moved"
release 1.8.5
cp "$work/update.sh.real" "$origin/update.sh"
run && fail "a release whose finish failed was kept" "" || CHECKS=$((CHECKS + 1))
check "it names update.sh's failure" has 'v1.8.5 was unhealthy (update.sh failed after checking out v1.8.5: !!! the service did not come back (test))'
check "it skipped the health runs" bash -c '! grep -q "checking again in" "$1"' _ "$out"
check "back at v1.8.0" test "$(at)" = v1.8.0
check "v1.8.5 is on the bad list" grep -qx v1.8.5 "$work/state/bad"

echo "== autoupdate: one run at a time"
mkdir "$work/state/autoupdate.lock"
run || fail "a locked run failed" "$(tail -n 5 "$out")"
check "a held lock skips" has 'another run holds the lock'
# A lock made after this boot is a live run's, even with the boot time known (OPS-185).
TELEMETRY_BOOT_TIME="$(date -d '5 minutes ago' +%s)" run || fail "a locked run (lock after boot) failed" "$(tail -n 5 "$out")"
check "a lock made after boot still skips" has 'another run holds the lock'
# A lock made before this boot belongs to a run the reboot killed: it's taken over at once (OPS-185).
touch -d '10 minutes ago' "$work/state/autoupdate.lock"
TELEMETRY_BOOT_TIME="$(date -d '5 minutes ago' +%s)" run || true
check "a lock from before boot is taken over" bash -c '! grep -q "another run holds the lock" "$1"' _ "$out"
check "and released when the run ends" test ! -e "$work/state/autoupdate.lock"
rmdir "$work/state/autoupdate.lock" 2>/dev/null || true

echo "== autoupdate: .env can only say canary, main or off"
release 1.9.0
ring; printf 'TELEMETRY_UPDATE_RING=canary; rm -rf /\n' >>"$box/.env"
run || true
check "a junk value counts as main (the default)" has "v1.9.0 soaks until"

echo "== autoupdate: Pane's brakes: paused stops every ring, skip passes a tag over (OPS-158)"
sed -i '/^TELEMETRY_UPDATE_RING=/d' "$box/.env"; ring canary
www="$work/www"; mkdir -p "$www/fleet"
python3 -m http.server 8429 --bind 127.0.0.1 --directory "$www" >/dev/null 2>&1 &
srv=$!
trap 'kill "$srv" 2>/dev/null || true; rm -rf "$work" "$out"' EXIT
for _ in $(seq 1 50); do curl -s -o /dev/null http://127.0.0.1:8429/ && break; sleep 0.1; done
fleet() { printf '%s' "$1" >"$www/fleet/updates.json"; }
FAKE_GOOD=v1.9.0 run || fail "bringing the canary up to date failed" "$(tail -n 8 "$out")"
start="$(at)"
check "the canary starts current (v1.9.0)" test "$start" = v1.9.0
# The default is Pane's admin site (checked at the end of this section); here, a local stand-in.
export TELEMETRY_FLEET_SETTINGS_URL="http://127.0.0.1:8429/fleet/updates.json"
release 1.10.0
fleet '{"paused": true, "skip": []}'
# A tripwire in the run user's venv: root must never run it (Errata, OPS-158: .pth files run even under -I).
mkdir -p "$box/venv/bin"
printf '#!/bin/sh\necho "$(id -u) $*" >>"%s/venv-ran"\nexit 0\n' "$work" >"$box/venv/bin/python"
chmod 0755 "$box/venv/bin/python"
run || fail "a Pane pause failed" "$(tail -n 5 "$out")"
check "paused on Pane stops a canary" has 'autoupdate: paused: paused on Pane'
check "the settings were read with the system Python, never the venv's" test ! -e "$work/venv-ran"
check "it didn't move" test "$(at)" = "$start"
check "a pause is a healthy run" hb_ok true
mkdir -p "$work/tmpd"; TMPDIR="$work/tmpd" run >/dev/null 2>&1 || true
check "a paused run leaves no temp folder behind" test -z "$(ls -A "$work/tmpd")"
ring
run || true
check "and the main ring" has 'autoupdate: paused: paused on Pane'
ring canary
fleet '{"paused": false, "skip": ["v1.10.0"]}'
run || fail "a skip failed" "$(tail -n 5 "$out")"
check "a skipped tag isn't taken" has "(v1.10.0 skipped on Pane)"
check "it didn't move" test "$(at)" = "$start"
release 1.11.0
FAKE_GOOD=v1.11.0 run || fail "the next release after a skip failed" "$(tail -n 8 "$out")"
check "the next good release is taken" has "updated: $start -> v1.11.0"
fleet '{"paused": true, "extra": 1}'
release 1.12.0
FAKE_GOOD=v1.12.0 run || fail "a refused settings file stopped the update" "$(tail -n 8 "$out")"
check "an unknown key is refused, and said" has "Pane's update settings were refused"
check "a refused file can't pause anything: it carries on" has 'updated: v1.11.0 -> v1.12.0'
for bad in '{"paused": "yes"}' '{"paused": true, "paused": false}' '{"skip": ["latest"]}' '[true]' 'not json'; do
    bn=$((${bn:-0} + 1)); fleet "$bad"; release "1.13.$bn"
    run >/dev/null 2>&1 || true
    check "refused: $bad" has "Pane's update settings were refused"
done
rm -f "$www/fleet/updates.json"
release 1.14.0
FAKE_GOOD=v1.14.0 run || fail "no settings file stopped the update" "$(tail -n 8 "$out")"
check "no file on Pane: it says so and carries on" has "Pane's update settings weren't read"
check "and updates" has 'updated: .* -> v1.14.0'
kill "$srv" 2>/dev/null; wait "$srv" 2>/dev/null || true
release 1.15.0
FAKE_GOOD=v1.15.0 run || fail "Pane down stopped the update" "$(tail -n 8 "$out")"
check "Pane down: carries on by age" has 'updated: v1.14.0 -> v1.15.0'
export TELEMETRY_FLEET_SETTINGS_URL=""
release 1.16.0
FAKE_GOOD=v1.16.0 run || true
check "an empty TELEMETRY_FLEET_SETTINGS_URL doesn't read Pane at all" bash -c '! grep -q "update settings" "$1"' _ "$out"
unset TELEMETRY_FLEET_SETTINGS_URL
# A curl that notes the settings URL it's given and answers as if Pane can't be reached (no network here).
realcurl="$(PATH="${PATH#"$work/bin:"}" command -v curl)"
cat >"$work/bin/curl" <<SH
#!/usr/bin/env bash
for a in "\$@"; do case "\$a" in *fleet/updates.json*) echo "\$a" >>"$work/curl-urls"; exit 7 ;; esac; done
exec "$realcurl" "\$@"
SH
chmod +x "$work/bin/curl"
release 1.17.0
FAKE_GOOD=v1.17.0 run || true
check "by default, a box with PANE_URL reads https://pane.soyarma.net/fleet/updates.json" grep -q 'https://pane.soyarma.net/fleet/updates.json' "$work/curl-urls"
sed -i '/^PANE_URL=/d' "$box/.env"
release 1.18.0
: >"$work/curl-urls"; FAKE_GOOD=v1.18.0 run || true
check "a box with Pane off (no PANE_URL) doesn't read Pane" bash -c '! grep -q "pane.soyarma.net" "$1"' _ "$work/curl-urls"
printf 'PANE_URL=http://pane:8427\n' >>"$box/.env"
rm -f "$work/bin/curl"
export TELEMETRY_FLEET_SETTINGS_URL=""

echo "== autoupdate: lines a release leaves out on purpose (OPS-174)"
# The eight cloud boxes, Dec 6: v1.12.4 stopped sending one line per virtual disk on purpose, and the old rule
# ("fewer lines than before") rolled it back. A release now says what it leaves out, by reason; the updater
# counts that against the baseline's own count, ignores reasons it doesn't know, and refuses a release that
# declares more than half the baseline as skipped.
# Each run below must be answered by the shared fake: one left behind by an earlier section would make
# these checks pass or fail for the wrong reason (it happened: the L3 fake answered for weeks).
answered() { grep -qx "std start $1" "$FAKE_JOURNAL.calls" 2>/dev/null; }
check "the shared fake is the one in place" cmp -s "$work/systemctl.std" "$work/bin/systemctl"
ring canary
cur="$(at)"
release 1.19.0
FAKE_GOOD=$cur FAKE_NEW_LINES=8 run && fail "an undeclared drop was kept" "" || CHECKS=$((CHECKS + 1))
check "one line fewer, said nowhere: rolled back" has 'v1.19.0 was unhealthy (it pushed 8 lines, fewer than the 9 before)'
check "v1.19.0 was checked by the shared fake" answered v1.19.0
release 1.20.0
FAKE_GOOD=$cur FAKE_NEW_LINES=8 FAKE_NEW_SKIPS="vdisk=1 wsl=0" run || fail "a declared drop was rolled back" "$(tail -n 5 "$out")"
check "the same drop, declared, from an old-form baseline: updated" has "updated: $cur -> v1.20.0 (8 lines, 1 more left out on purpose; baseline 9)"
check "at v1.20.0" test "$(at)" = v1.20.0
check "v1.20.0 was checked by the shared fake" answered v1.20.0
release 1.21.0
FAKE_GOOD=v1.20.0 FAKE_LINES=8 FAKE_SKIPS="vdisk=1 wsl=0" FAKE_NEW_LINES=7 FAKE_NEW_SKIPS="vdisk=1 wsl=0" run \
    && fail "a real loss behind a stale skip count was kept" "" || CHECKS=$((CHECKS + 1))
check "new form to new form, the same skip and one more line gone: rolled back (no stale credit)" \
    has 'v1.21.0 was unhealthy (it pushed 7 lines, fewer than the 8 before)'
check "v1.21.0 was checked by the shared fake" answered v1.21.0
release 1.22.0
FAKE_GOOD=v1.20.0 FAKE_LINES=8 FAKE_SKIPS="vdisk=1 wsl=0" FAKE_NEW_LINES=7 FAKE_NEW_SKIPS="vdisk=1 wsl=0 mystery=1" run \
    && fail "an unknown reason counted" "" || CHECKS=$((CHECKS + 1))
check "a reason the updater doesn't know counts as nothing" has 'v1.22.0 was unhealthy (it pushed 7 lines, fewer than the 8 before)'
check "v1.22.0 was checked by the shared fake" answered v1.22.0
release 1.23.0
FAKE_GOOD=v1.20.0 FAKE_LINES=8 FAKE_SKIPS="vdisk=1 wsl=0" FAKE_NEW_LINES=7 FAKE_NEW_SKIPS="vdisk=x wsl=-1 vdisk" run \
    && fail "a malformed count counted" "" || CHECKS=$((CHECKS + 1))
check "malformed counts count as nothing" has 'v1.23.0 was unhealthy (it pushed 7 lines, fewer than the 8 before)'
check "v1.23.0 was checked by the shared fake" answered v1.23.0
release 1.24.0
FAKE_GOOD=v1.20.0 FAKE_LINES=8 FAKE_SKIPS="vdisk=1 wsl=0" FAKE_NEW_LINES=3 FAKE_NEW_SKIPS="vdisk=6 wsl=0" run \
    && fail "a gutted release was waved through" "" || CHECKS=$((CHECKS + 1))
check "declaring over half the baseline as skipped: rolled back as suspect" \
    has 'v1.24.0 was unhealthy (it declared 5 more lines left out on purpose, over half the 8 before (suspect))'
check "v1.24.0 was checked by the shared fake" answered v1.24.0
release 1.25.0
FAKE_GOOD=v1.20.0 FAKE_LINES=8 FAKE_SKIPS="vdisk=1 wsl=0" FAKE_NEW_LINES=6 FAKE_NEW_SKIPS="vdisk=1 wsl=2" run \
    || fail "a further declared skip was rolled back" "$(tail -n 5 "$out")"
check "new form to new form, two more declared: updated" has 'updated: v1.20.0 -> v1.25.0 (6 lines, 2 more left out on purpose; baseline 8)'
check "v1.25.0 was checked by the shared fake" answered v1.25.0
release 1.26.0
FAKE_GOOD=v1.25.0 FAKE_LINES=6 FAKE_SKIPS="vdisk=1 wsl=2" FAKE_NEW_LINES=7 FAKE_NEW_SKIPS="vdisk=1 wsl=0" run \
    && fail "a release that stopped skipping but didn't send the lines was kept" "" || CHECKS=$((CHECKS + 1))
check "a release that stops skipping must send those lines back" \
    has 'v1.26.0 was unhealthy (it pushed 7 lines, fewer than the 6 before)'

check "v1.26.0 was checked by the shared fake" answered v1.26.0

echo "== autoupdate: a quiet unit, kept in step with the release by the updater (OPS-189)"
# The updater renders the checkout's service/telemetry.service over the installed unit, keeping its
# User=, at the start of each run, after an update and after a rollback. The fake writes a run's output
# to the last-run file only when the installed unit is the quiet one, so a pass proves it was installed.
export TELEMETRY_UNIT_DIR="$work/units" TELEMETRY_LAST_RUN="$work/last-run"
unit="$work/units/system-telemetry.service"
mkdir -p "$work/units" "$box/venv/bin"
ln -sf "$(command -v python3)" "$box/venv/bin/python"   # systemd-analyze verify wants ExecStart to exist
render() { sed -e "s#__INSTALL_DIR__#$box#g" -e "s#__RUN_USER__#telemetry#g"; }
# The template before OPS-189: today's, without the four quiet settings (no git history needed in CI).
old_tpl="$(sed -e '/^StandardOutput=truncate:/d' -e '/^StandardError=journal$/d' -e '/^SyslogLevel=/d' -e '/^LogLevelMax=/d' "$SRC/service/telemetry.service")"
check "the old template has no quiet settings" bash -c '! grep -qE "^(LogLevelMax|StandardOutput)=" <<<"$1"' _ "$old_tpl"
printf '%s\n' "$old_tpl" | render >"$unit"
cur="$(at)"
mkdir -p "$origin/service"; cp "$SRC/service/telemetry.service" "$origin/service/"
release 1.27.0
FAKE_GOOD=v1.27.0 run || fail "the update to a quiet release failed" "$(tail -n 8 "$out")"
check "it updated" has "updated: $cur -> v1.27.0"
check "it says it refreshed the unit, after the update" has 'telemetry unit refreshed from the checkout (after the update to v1.27.0)'
check "the unit is the quiet one" grep -qx 'LogLevelMax=warning' "$unit"
check "it keeps the run user" grep -qx 'User=telemetry' "$unit"
check "it points at this checkout" grep -qx "ExecStart=$box/venv/bin/python -m telemetry" "$unit"
check "it's 0644" test "$(stat -c %a "$unit")" = 644
check "no placeholders are left" bash -c '! grep -q __ "$1"' _ "$unit"
check "systemd was reloaded" grep -q '^std daemon-reload' "$FAKE_JOURNAL.calls"
check "the health check read the last-run file" grep -qx 'telemetry v1.27.0' "$work/last-run"
check "and the journal had nothing" test ! -s "$FAKE_JOURNAL"
run || fail "a current run failed" "$(tail -n 5 "$out")"
check "a unit already in step isn't touched" bash -c '! grep -q "unit refreshed" "$1"' _ "$out"

echo "== autoupdate: a last-run file from before the check doesn't count (Errata L1)"
release 1.28.0
touch -d '1 hour ago' "$work/last-run"
FAKE_NOOP_START=1 run && fail "an old last-run file stood in for a run" "" || CHECKS=$((CHECKS + 1))
check "the baseline fails on it" has "isn't healthy before updating (the run didn't say 'telemetry v1.27.0')"
check "still at v1.27.0" test "$(at)" = v1.27.0
# A symlink made by the run itself, to a file the run wrote: both fresh, so only the symlink check refuses it.
TELEMETRY_LAST_RUN="$work/last-run.link" FAKE_LINK_LAST_RUN="$work/elsewhere" run && fail "a symlinked last-run file was read" "" || CHECKS=$((CHECKS + 1))
check "the fake made a fresh symlink" test -L "$work/last-run.link"
check "a symlinked last-run file isn't read" has "isn't healthy before updating"
rm -f "$work/last-run.link"

echo "== autoupdate: a rollback puts the old release's unit back"
printf '%s\n' "$old_tpl" >"$origin/service/telemetry.service"
release 1.29.0
FAKE_GOOD=v1.27.0 FAKE_NEW_LINES=5 run && fail "an unhealthy release was kept" "$(cat "$out")" || CHECKS=$((CHECKS + 1))
check "the release's own (old) unit went in before its health check" has 'telemetry unit refreshed from the checkout (after the update to v1.29.0)'
check "it was judged on the journal, as an old unit logs" has 'v1.29.0 was unhealthy (it pushed 5 lines, fewer than the 9 before)'
check "the rollback put the quiet unit back" has 'telemetry unit refreshed from the checkout (after the rollback to v1.27.0)'
check "the unit is quiet again" grep -qx 'LogLevelMax=warning' "$unit"
check "back at v1.27.0" test "$(at)" = v1.27.0

echo "== autoupdate: a unit that won't verify, a symlink, or an odd User= is left alone"
cp "$SRC/service/telemetry.service" "$origin/service/"
sed -i 's/^LogLevelMax=warning/LogLevelMax=banana/' "$origin/service/telemetry.service"
release 1.30.0
FAKE_GOOD=v1.30.0 run || fail "a release with a bad unit failed to update" "$(tail -n 8 "$out")"
check "it says the unit doesn't verify" has "telemetry.service doesn't verify"
check "the installed unit is unchanged" grep -qx 'LogLevelMax=warning' "$unit"
check "and the release still went in" test "$(at)" = v1.30.0
cp "$SRC/service/telemetry.service" "$origin/service/"
release 1.31.0
mv "$unit" "$work/real.service"; ln -s "$work/real.service" "$unit"
printf '# differs from the template, so a refresh would write\n' >>"$work/real.service"
cp "$work/real.service" "$work/real.before"
FAKE_GOOD=v1.31.0 run || true
check "a symlinked unit isn't replaced" test -L "$unit"
check "or written through" cmp -s "$work/real.service" "$work/real.before"
rm -f "$unit"; mv "$work/real.service" "$unit"
sed -i 's/^User=.*/User=$(whoami)/' "$unit"; cp "$unit" "$work/odd.before"
sed -i 's/^LogLevelMax=.*/LogLevelMax=notice/' "$unit"; cp "$unit" "$work/odd.before"
run || true
check "an odd User= is said" has "User= isn't a plain user name"
check "and the unit is left as it is" cmp -s "$unit" "$work/odd.before"
unset TELEMETRY_UNIT_DIR TELEMETRY_LAST_RUN
echo
if [ "$FAILS" -gt 0 ]; then echo "AUTOUPDATE CHECKS FAILED: $FAILS of $((CHECKS + FAILS))"; exit 1; fi
echo "AUTOUPDATE CHECKS PASSED: $CHECKS checks"
