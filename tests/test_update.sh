#!/usr/bin/env bash
# tests/test_update.sh — update.sh against a local repo standing in for GitHub (OPS-19).
# Needs root (update.sh refuses to run without it on Linux). CI: sudo bash tests/test_update.sh
set -Eeuo pipefail
cd "$(dirname "$0")/.."
SRC="$PWD"
FAILS=0; CHECKS=0
fail() { printf '!!! %s\n    %s\n' "$1" "$2" >&2; FAILS=$((FAILS + 1)); }
check() { local name="$1"; shift; if "$@"; then CHECKS=$((CHECKS + 1)); else fail "$name" "ran: $*"; fi; }
has() { grep -q -- "$1" "$out"; }

if [ "$(id -u)" != 0 ]; then echo "test_update.sh needs root: sudo bash tests/test_update.sh" >&2; exit 1; fi
work="$(mktemp -d)"; out="$(mktemp)"
trap 'rm -rf "$work" "$out"' EXIT
G=(git -c user.name=test -c user.email=test@example.invalid -c init.defaultBranch=main)

# The "GitHub" repo: v1.0.0 is this checkout's update.sh; v1.1.0 changes update.sh (so the
# re-exec is visible) and release.txt (so the files show which release is checked out).
origin="$work/origin"
mkdir -p "$origin/telemetry"
cp "$SRC/update.sh" "$SRC/.gitignore" "$SRC/requirements.txt" "$origin/"
printf '"""fixture"""\n' >"$origin/telemetry/__init__.py"
printf 'release 1.0.0\n' >"$origin/release.txt"
"${G[@]}" -C "$origin" init -q
"${G[@]}" -C "$origin" add -A
"${G[@]}" -C "$origin" commit -qm v1.0.0
"${G[@]}" -C "$origin" tag -a v1.0.0 -m v1.0.0
sed -i 's/Skipping pip and the service/Skipping pip and the service (new update.sh)/' "$origin/update.sh"
printf 'release 1.1.0\n' >"$origin/release.txt"
"${G[@]}" -C "$origin" commit -qam v1.1.0
# Lightweight, as release.sh's tags are (GitHub makes them); v1.0.0 above is annotated.
"${G[@]}" -C "$origin" tag v1.1.0
# A tag whose name merely ends like a release must never be picked (Errata, OPS-19 L2).
"${G[@]}" -C "$origin" tag x/refs/tags/v99.0.0 v1.0.0
# Nor one with a leading zero, though it's on main and sorts newest (OPS-54).
"${G[@]}" -C "$origin" tag v9.0.08 v1.1.0
export TELEMETRY_REPO="$origin" TELEMETRY_SKIP_SERVICE=1
# First-seen records and the trusted signers live outside the checkout; keep the tests' own.
export TELEMETRY_STATE_DIR="$work/state" TELEMETRY_ALLOWED_SIGNERS="$work/no-signers-yet"
# The installed self-updater's folder: the tests' own, never this machine's /usr/local/sbin (OPS-158).
export TELEMETRY_SBIN="$work/sbin"
# The installed updater timer's folder: the tests' own, never this machine's /etc/systemd/system (OPS-185).
export TELEMETRY_UNIT_DIR="$work/units"

# A box from the tarball days: v1.0.0's files, no .git, plus its own config and secrets.
box="$work/box"
mkdir -p "$box"
"${G[@]}" -C "$origin" archive v1.0.0 | tar -x -C "$box"
printf 'PANE_URL=http://pane:8427\n' >"$box/.env"
mkdir -p "$box/secrets" "$box/venv" "$box/logs"
printf 'token\n' >"$box/secrets/pane_token"; touch "$box/venv/marker" "$box/logs/telemetry.log"
printf '# a hand edit from the tarball days\n' >>"$box/requirements.txt"
at() { git -c safe.directory="$box" -C "$box" describe --tags --exact-match HEAD 2>/dev/null; }

echo "== update.sh: a conversion whose fetch fails leaves no .git, and the rerun works"
bash "$box/update.sh" v9.9.9 >"$out" 2>&1 && fail "a missing tag was accepted" "" || CHECKS=$((CHECKS + 1))
check "it says it couldn't fetch" has '!!! could not fetch v9.9.9'
check "the half-made .git is removed" test ! -e "$box/.git"
check "So far says so" has 'the .git this run started was removed'

echo "== update.sh: a tarball install is converted to the newest tag, keeping its config"
if bash "$box/update.sh" >"$out" 2>&1; then CHECKS=$((CHECKS + 1)); else fail "the conversion failed" "$(tail -n 8 "$out")"; fi
check "it says it's converting" has 'converting this install to a git checkout'
check "it's at v1.1.0" test "$(at)" = v1.1.0
check "the new update.sh finished the run (the re-exec)" has '(new update.sh)'
check ".env is kept" grep -q 'PANE_URL=http://pane:8427' "$box/.env"
check "secrets/ is kept" test -f "$box/secrets/pane_token"
check "the venv and logs are kept" test -f "$box/venv/marker" -a -f "$box/logs/telemetry.log"
check "git sees no local changes" test -z "$(git -c safe.directory="$box" -C "$box" status --porcelain --untracked-files=no)"
check "the newest real tag won, not x/refs/tags/v99.0.0 or v9.0.08" test "$(at)" = v1.1.0
check "the hand-edited file is listed" has 'requirements.txt'
check "and its old copy is kept" bash -c 'grep -q "a hand edit from the tarball days" "$1"/.pre-update-*/requirements.txt' _ "$box"
check "the finish was recorded" test "$(cat "$box/.git/telemetry-finished")" = v1.1.0

echo "== update.sh: a second run changes nothing"
bash "$box/update.sh" >"$out" 2>&1 || fail "the second run failed" "$(tail -n 8 "$out")"
check "it says it's already there" has 'Already at v1.1.0'

echo "== update.sh: a release tag off main is refused, newest or named, before any checkout (OPS-54)"
"${G[@]}" -C "$origin" checkout -q -b unreviewed v1.1.0
printf 'PWNED\n' >"$origin/pwned.txt"
"${G[@]}" -C "$origin" add pwned.txt
"${G[@]}" -C "$origin" commit -qm unreviewed
"${G[@]}" -C "$origin" tag v1.2.0
"${G[@]}" -C "$origin" checkout -q main
bash "$box/update.sh" >"$out" 2>&1 && fail "the newest tag, off main, was installed" "$(tail -n 4 "$out")" || CHECKS=$((CHECKS + 1))
check "it says the tag isn't on main" has "!!! v1.2.0 isn't on main"
check "it names the commit" has "which main doesn't contain"
check "still at v1.1.0" test "$(at)" = v1.1.0
check "nothing from the branch reached the box" test ! -e "$box/pwned.txt"
check "the rogue tag isn't kept on the box" bash -c '! git -c safe.directory="$1" -C "$1" rev-parse -q --verify refs/tags/v1.2.0' _ "$box"
bash "$box/update.sh" v1.2.0 >"$out" 2>&1 && fail "a named tag off main was installed" "" || CHECKS=$((CHECKS + 1))
check "named, it's refused too" has "!!! v1.2.0 isn't on main"
check "and the box is still at v1.1.0" test "$(at)" = v1.1.0
box3="$work/box3"; mkdir -p "$box3"
"${G[@]}" -C "$origin" archive v1.0.0 | tar -x -C "$box3"
bash "$box3/update.sh" >"$out" 2>&1 && fail "a conversion installed a tag off main" "" || CHECKS=$((CHECKS + 1))
check "a conversion refuses it" has "!!! v1.2.0 isn't on main"
check "and removes the .git it started" test ! -e "$box3/.git"
check "So far says nothing was changed" has 'the .git this run started was removed'
"${G[@]}" -C "$origin" tag -d v1.2.0 >/dev/null

echo "== update.sh: a finish that didn't complete is finished on the rerun"
rm -f "$box/.git/telemetry-finished"
bash "$box/update.sh" >"$out" 2>&1 || fail "the rerun after an unfinished finish failed" "$(tail -n 8 "$out")"
check "it finishes instead of saying it's already there" has "last finish (pip, restart) didn't complete"
check "and records it" test "$(cat "$box/.git/telemetry-finished")" = v1.1.0

echo "== update.sh: an older named tag needs --rollback (OPS-75)"
bash "$box/update.sh" v1.0.0 >"$out" 2>&1 && fail "a downgrade ran without --rollback" "" || CHECKS=$((CHECKS + 1))
check "it says the tag is older" has '!!! v1.0.0 is older than this box'"'"'s v1.1.0'
check "and how to go back on purpose" has 'update.sh --rollback v1.0.0'
check "it's still at v1.1.0" test "$(at)" = v1.1.0
bash "$box/update.sh" --rollback >"$out" 2>&1 && fail "--rollback without a tag ran" "" || CHECKS=$((CHECKS + 1))
check "--rollback needs a tag" has '!!! --rollback needs a tag'
bash "$box/update.sh" --rollback v1.0.0 >"$out" 2>&1 || fail "update.sh --rollback v1.0.0 failed" "$(tail -n 8 "$out")"
check "it's at v1.0.0" test "$(at)" = v1.0.0
check "the files are v1.0.0's" grep -qx 'release 1.0.0' "$box/release.txt"
bash "$box/update.sh" >"$out" 2>&1 || fail "back to the newest failed" "$(tail -n 8 "$out")"
check "and back to v1.1.0" test "$(at)" = v1.1.0

echo "== update.sh: local changes are refused, and nothing is changed"
printf '# a hand edit\n' >>"$box/telemetry/__init__.py"
bash "$box/update.sh" v1.0.0 >"$out" 2>&1 && fail "a dirty install was updated" "$(tail -n 4 "$out")" || CHECKS=$((CHECKS + 1))
check "it says why, in the house format" has '!!! this install has local changes'
check "it names the file" has 'telemetry/__init__.py'
check "So far says nothing was changed" has 'So far: nothing was changed'
check "still at v1.1.0" test "$(at)" = v1.1.0
check "the hand edit is still there" grep -q 'a hand edit' "$box/telemetry/__init__.py"
git -c safe.directory="$box" -C "$box" checkout -q -- telemetry/__init__.py

echo "== update.sh: a half-made .git from an interrupted conversion is resumed"
box2="$work/box2"; mkdir -p "$box2"
"${G[@]}" -C "$origin" archive v1.0.0 | tar -x -C "$box2"
printf 'X=1\n' >"$box2/.env"
git -C "$box2" init -q; git -C "$box2" remote add origin "$origin"
bash "$box2/update.sh" >"$out" 2>&1 || fail "the resume failed" "$(tail -n 8 "$out")"
check "it says it's resuming" has 'resuming it'
check "it's at v1.1.0" test "$(git -c safe.directory="$box2" -C "$box2" describe --tags --exact-match HEAD)" = v1.1.0
check ".env is kept" grep -q 'X=1' "$box2/.env"

echo "== update.sh: an install an older update.sh fetched shallow is unshallowed, so a downgrade works"
box4="$work/box4"; mkdir -p "$box4"
git -C "$box4" init -q
git -C "$box4" remote add origin "$origin"
git -C "$box4" fetch -q --depth 1 origin refs/tags/v1.1.0:refs/tags/v1.1.0
git -C "$box4" checkout -q --detach refs/tags/v1.1.0
printf 'v1.1.0\n' >"$box4/.git/telemetry-finished"
check "the old-style install is shallow" test "$(git -C "$box4" rev-parse --is-shallow-repository)" = true
bash "$box4/update.sh" --rollback v1.0.0 >"$out" 2>&1 || fail "the downgrade on a shallow install failed" "$(tail -n 8 "$out")"
check "it's at v1.0.0" test "$(git -C "$box4" describe --tags --exact-match HEAD)" = v1.0.0
check "with v1.0.0's files" grep -qx 'release 1.0.0' "$box4/release.txt"
check "and isn't shallow any more" test "$(git -C "$box4" rev-parse --is-shallow-repository)" = false

echo "== update.sh: an install dir that isn't root's is refused"
chown 65534 "$box/.git"
bash "$box/update.sh" >"$out" 2>&1 && fail "a non-root .git was accepted" "" || CHECKS=$((CHECKS + 1))
check "it says whose it is" has "!!! the install dir isn't root's"
chown 0 "$box/.git"

echo "== update.sh: bad input and a missing deploy key are refused"
bash "$box/update.sh" 1.2 >"$out" 2>&1 && fail "'1.2' was accepted" "" || CHECKS=$((CHECKS + 1))
check "a bad tag says what a tag looks like" has 'vX.Y.Z'
bash "$box/update.sh" v1.02.0 >"$out" 2>&1 && fail "'v1.02.0' was accepted" "" || CHECKS=$((CHECKS + 1))
check "a leading zero is refused too" has '!!! not a release tag'
TELEMETRY_REPO=git@github.com:example/none.git TELEMETRY_DEPLOY_KEY="$work/nope" bash "$box/update.sh" >"$out" 2>&1 \
    && fail "a missing key was accepted" "" || CHECKS=$((CHECKS + 1))
check "a missing key says how to make one" has '!!! no deploy key on this box'
check "still at v1.1.0 after both" test "$(at)" = v1.1.0

echo "== update.sh: v1.10.0 is newer than v1.9.0 (by number, not text; Errata, OPS-47 Low)"
for v in 1.9.0 1.10.0; do
    printf 'release %s\n' "$v" >"$origin/release.txt"
    "${G[@]}" -C "$origin" commit -qam "v$v"
    "${G[@]}" -C "$origin" tag "v$v"
done
"${G[@]}" -C "$origin" tag v1.2.0 v1.9.0   # made last, sorts between them as text, oldest as numbers
bash "$box/update.sh" >"$out" 2>&1 || fail "the update to v1.10.0 failed" "$(tail -n 8 "$out")"
check "it's at v1.10.0, not v1.9.0 or v1.2.0" test "$(at)" = v1.10.0
check "with v1.10.0's files" grep -qx 'release 1.10.0' "$box/release.txt"

echo "== update.sh: with a trusted signers file, only tags signed by a key in it install (OPS-75)"
ssh-keygen -q -t ed25519 -N '' -C trusted -f "$work/trusted"
ssh-keygen -q -t ed25519 -N '' -C stranger -f "$work/stranger"
signers="$work/allowed_signers"
printf 'malorie namespaces="git" %s\n' "$(cat "$work/trusted.pub")" >"$signers"
chmod 644 "$signers"
export TELEMETRY_ALLOWED_SIGNERS="$signers"
S=("${G[@]}" -c gpg.format=ssh -c gpg.ssh.program=ssh-keygen)
release() {   # version, then how to tag it: unsigned | lightweight | <key file>
    printf 'release %s\n' "$1" >"$origin/release.txt"
    "${G[@]}" -C "$origin" commit -qam "v$1"
    case "$2" in
        lightweight) "${G[@]}" -C "$origin" tag "v$1" ;;
        unsigned)    "${G[@]}" -C "$origin" tag -a "v$1" -m "v$1" ;;
        *)           "${S[@]}" -c user.signingkey="$2" -C "$origin" tag -s "v$1" -m "v$1" ;;
    esac
}
release 1.11.0 lightweight
bash "$box/update.sh" >"$out" 2>&1 && fail "a lightweight tag was installed" "" || CHECKS=$((CHECKS + 1))
check "a lightweight tag is refused as unsigned" has '!!! v1.11.0 isn'"'"'t signed'
check "and nothing moved" test "$(at)" = v1.10.0
"${G[@]}" -C "$origin" tag -d v1.11.0 >/dev/null
"${G[@]}" -C "$origin" tag -a v1.11.0 -m v1.11.0
bash "$box/update.sh" >"$out" 2>&1 && fail "an unsigned annotated tag was installed" "" || CHECKS=$((CHECKS + 1))
check "an unsigned annotated tag is refused" has '!!! v1.11.0 isn'"'"'t signed'
"${G[@]}" -C "$origin" tag -d v1.11.0 >/dev/null
"${S[@]}" -c user.signingkey="$work/stranger" -C "$origin" tag -s v1.11.0 -m v1.11.0
bash "$box/update.sh" >"$out" 2>&1 && fail "a stranger's signature was accepted" "" || CHECKS=$((CHECKS + 1))
check "a key not in the file is refused" has '!!! v1.11.0 isn'"'"'t signed by a trusted key'
# The case Errata asked about: git says "Good signature" for the stranger's valid signature, then
# "No principal matched" and exits 1. update.sh refuses on that, and the file alone decides:
check "git's own words show the signature was valid but unlisted" has 'No principal matched'
cat "$signers" "$work/stranger.pub" | awk 'NR == 1 { print; next } { print "stranger namespaces=\"git\" " $0 }' >"$work/both"
check "the same tag verifies once the stranger is listed (so the file is what refused it)" \
    git -C "$origin" -c gpg.ssh.program=ssh-keygen -c gpg.ssh.allowedSignersFile="$work/both" verify-tag v1.11.0
check "still at v1.10.0" test "$(at)" = v1.10.0
check "the refused tag isn't kept locally" bash -c '! git -c safe.directory="$1" -C "$1" rev-parse -q --verify refs/tags/v1.11.0' _ "$box"
"${G[@]}" -C "$origin" tag -d v1.11.0 >/dev/null
"${S[@]}" -c user.signingkey="$work/trusted" -C "$origin" tag -s v1.11.0 -m v1.11.0
bash "$box/update.sh" >"$out" 2>&1 || fail "a trusted signature was refused" "$(tail -n 8 "$out")"
check "a trusted signature installs" test "$(at)" = v1.11.0
check "it says whose key" has "v1.11.0 is signed by malorie's trusted key"
check "the first sight is recorded" grep -q '^v1.11.0 ' "$work/state/tags"
check "and the box is marked as verified from now on" grep -q ' v1.11.0$' "$work/state/verified"

echo "== update.sh: a tag that moved after the box first saw it is refused (OPS-75)"
release 1.12.0 "$work/trusted"
bash "$box/update.sh" >"$out" 2>&1 || fail "v1.12.0 failed" "$(tail -n 8 "$out")"
bash "$box/update.sh" --rollback v1.11.0 >"$out" 2>&1 || fail "the rollback to v1.11.0 failed" "$(tail -n 8 "$out")"
"${G[@]}" -C "$origin" tag -d v1.12.0 >/dev/null
"${G[@]}" -C "$origin" commit -q --allow-empty -m "v1.12.0, again"
"${S[@]}" -c user.signingkey="$work/trusted" -C "$origin" tag -s v1.12.0 -m v1.12.0
git -c safe.directory="$box" -C "$box" tag -d v1.12.0 >/dev/null
bash "$box/update.sh" >"$out" 2>&1 && fail "a moved tag was installed" "" || CHECKS=$((CHECKS + 1))
check "it says the tag moved" has '!!! v1.12.0 has moved'
check "it stays at v1.11.0" test "$(at)" = v1.11.0

echo "== update.sh: the signers file must be root's; --auto needs one (OPS-75)"
chmod 666 "$signers"
bash "$box/update.sh" >"$out" 2>&1 && fail "a world-writable signers file was trusted" "" || CHECKS=$((CHECKS + 1))
check "a writable signers file is refused" has '!!! the trusted signers file isn'"'"'t locked down'
chmod 644 "$signers"
TELEMETRY_STATE_DIR="$work/state-auto" TELEMETRY_ALLOWED_SIGNERS="$work/missing" bash "$box/update.sh" --auto >"$out" 2>&1 && fail "--auto ran without signers" "" || CHECKS=$((CHECKS + 1))
check "--auto refuses without a signers file" has '!!! no trusted signers file'
TELEMETRY_ALLOWED_SIGNERS="$work/missing" bash "$box/update.sh" --rollback v1.10.0 >"$out" 2>&1 && fail "a verified box ran without its signers file" "" || CHECKS=$((CHECKS + 1))
check "once verified, a missing file is a refusal, --rollback included" has '!!! the trusted signers file is gone'
check "and nothing moved" test "$(at)" = v1.11.0
TELEMETRY_STATE_DIR="$work/state-new" TELEMETRY_ALLOWED_SIGNERS="$work/missing" bash "$box/update.sh" --rollback v1.10.0 >"$out" 2>&1 \
    || fail "a never-verified box's manual run without signers failed" "$(tail -n 8 "$out")"
check "a box never verified warns instead" has 'WARNING: no trusted signers file'
check "and goes ahead" test "$(at)" = v1.10.0
check "without marking itself verified" test ! -e "$work/state-new/verified"
bash "$box/update.sh" v1.11.0 >"$out" 2>&1 || fail "back to v1.11.0 failed" "$(tail -n 8 "$out")"

echo "== update.sh: when the newest tag is older than the installed one (deleted on GitHub), it stays (OPS-75)"
"${G[@]}" -C "$origin" tag -d v1.12.0 v1.11.0 >/dev/null
bash "$box/update.sh" >"$out" 2>&1 && fail "it went back to v1.10.0 on its own" "" || CHECKS=$((CHECKS + 1))
check "it refuses the older newest tag" has '!!! v1.10.0 is older than this box'"'"'s v1.11.0'
check "it stays at v1.11.0" test "$(at)" = v1.11.0

echo "== update.sh: finish installs from the hashed lock when the release has one (OPS-75)"
fin="$work/finbox"; mkdir -p "$fin/venv/bin" "$work/finbin"
cp "$SRC/update.sh" "$SRC/requirements.txt" "$SRC/requirements.lock" "$fin/"
"${G[@]}" -C "$fin" init -q
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >>"%s/pip-args"\n' "$work" >"$fin/venv/bin/python"
printf '#!/bin/bash\nexit 0\n' >"$work/finbin/systemctl"
chmod +x "$fin/venv/bin/python" "$work/finbin/systemctl"
PATH="$work/finbin:$PATH" TELEMETRY_SKIP_SERVICE=0 bash "$fin/update.sh" --finish v1.0.0 >"$out" 2>&1 \
    || fail "finish failed" "$(tail -n 6 "$out")"
check "pip got --require-hashes --no-deps and the lock" grep -q -- "--require-hashes --no-deps -r $fin/requirements.lock" "$work/pip-args"
rm -f "$fin/requirements.lock" "$work/pip-args"
PATH="$work/finbin:$PATH" TELEMETRY_SKIP_SERVICE=0 bash "$fin/update.sh" --finish v1.0.0 >"$out" 2>&1 \
    || fail "finish without a lock failed" "$(tail -n 6 "$out")"
check "a release without a lock still uses requirements.txt" grep -q -- "-r $fin/requirements.txt" "$work/pip-args"

echo "== update.sh: finish makes or puts right the inbox drop folder, and never fails over it (OPS-154)"
cp "$SRC/inbox-root.sh" "$fin/"
export TELEMETRY_INBOX_ROOT="$work/fin-inbox" TELEMETRY_INBOX_STATE="$work/fin-state"
PATH="$work/finbin:$PATH" TELEMETRY_SKIP_SERVICE=0 bash "$fin/update.sh" --finish v1.0.0 >"$out" 2>&1 \
    || fail "finish failed" "$(tail -n 6 "$out")"
check "finish made the drop folder (the stub service has no User=, so root's group)" \
    test "$(stat -c '%U %G %a' "$work/fin-inbox")" = "root root 3753"
chmod 0755 "$work/fin-inbox"
PATH="$work/finbin:$PATH" TELEMETRY_SKIP_SERVICE=0 bash "$fin/update.sh" --finish v1.0.0 >"$out" 2>&1 \
    || fail "finish failed" "$(tail -n 6 "$out")"
check "the next release puts a changed drop folder back" test "$(stat -c '%a' "$work/fin-inbox")" = 3753
rm -rf "$work/fin-inbox"; ln -s /etc "$work/fin-inbox"
if PATH="$work/finbin:$PATH" TELEMETRY_SKIP_SERVICE=0 bash "$fin/update.sh" --finish v1.0.0 >"$out" 2>&1; then CHECKS=$((CHECKS + 1)); else fail "a bad drop folder failed the update" "$(tail -n 6 "$out")"; fi
check "it says the drop folder wasn't set up, and the update finishes" has "The inbox drop folder wasn't set up"
check "/etc wasn't touched through the link" test "$(stat -c '%U %G %a' /etc)" = "root root 755"
rm -f "$work/fin-inbox"; unset TELEMETRY_INBOX_ROOT TELEMETRY_INBOX_STATE

echo "== update.sh: finish refreshes the installed self-updater from the release (OPS-158)"
mkdir -p "$TELEMETRY_SBIN"; upd="$TELEMETRY_SBIN/telemetry-autoupdate"
fin_run() { PATH="$work/finbin:$PATH" TELEMETRY_SKIP_SERVICE=0 bash "$fin/update.sh" --finish v1.0.0 >"$out" 2>&1; }
printf '#!/usr/bin/env bash\necho release updater\n' >"$fin/autoupdate.sh"
fin_run || fail "finish failed" "$(tail -n 6 "$out")"
check "no installed updater: none is made" test ! -e "$upd"
printf '#!/usr/bin/env bash\necho old updater\n' >"$upd"; chmod 0700 "$upd"
fin_run || fail "finish failed" "$(tail -n 6 "$out")"
check "the installed updater is replaced with the release's" cmp -s "$fin/autoupdate.sh" "$upd"
check "root-owned 0755" test "$(stat -c '%U %a' "$upd")" = "root 755"
check "it says so" has "Self-updater refreshed from v1.0.0"
check "no temp file is left" bash -c '! ls -A "$1" | grep -q "\.new\."' _ "$TELEMETRY_SBIN"
fin_run || fail "finish failed" "$(tail -n 6 "$out")"
check "an up-to-date updater is left alone, quietly" bash -c '! grep -q "Self-updater" "$1"' _ "$out"
printf '#!/usr/bin/env bash\nif then fi (\n' >"$fin/autoupdate.sh"
fin_run || fail "a broken release updater failed the finish" "$(tail -n 6 "$out")"
check "a copy that doesn't parse isn't installed" grep -q 'echo release updater' "$upd"
check "and it says so" has "autoupdate.sh doesn't parse; the installed self-updater is left as it is"
printf '#!/usr/bin/env bash\necho release updater 2\n' >"$fin/autoupdate.sh"
rm -f "$upd"; ln -s /etc/hostname "$upd"
fin_run || fail "a linked updater failed the finish" "$(tail -n 6 "$out")"
check "a link isn't written through" test -L "$upd"
check "/etc/hostname untouched" bash -c '! grep -q "release updater" /etc/hostname'
rm -f "$upd" "$fin/autoupdate.sh"
printf 'x\n' >"$upd"
fin_run || fail "a release with no autoupdate.sh failed the finish" "$(tail -n 6 "$out")"
check "a release with no autoupdate.sh leaves the installed one" test "$(cat "$upd")" = x
rm -f "$upd"

echo "== update.sh: finish refreshes the installed updater timer from the release (OPS-185)"
mkdir -p "$TELEMETRY_UNIT_DIR" "$fin/service"; tmr="$TELEMETRY_UNIT_DIR/telemetry-autoupdate.timer"
printf '[Unit]\nDescription=t\n[Timer]\nOnBootSec=2min\nOnUnitActiveSec=1h\nUnit=telemetry-autoupdate.service\n[Install]\nWantedBy=timers.target\n' >"$fin/service/autoupdate.timer"
fin_run || fail "finish failed" "$(tail -n 6 "$out")"
check "no installed timer: none is made" test ! -e "$tmr"
printf '[Timer]\nOnBootSec=20min\n' >"$tmr"; chmod 0600 "$tmr"
fin_run || fail "finish failed" "$(tail -n 6 "$out")"
check "the installed timer is replaced with the release's" cmp -s "$fin/service/autoupdate.timer" "$tmr"
check "root-owned 0644" test "$(stat -c '%U %a' "$tmr")" = "root 644"
check "it says so" has "Self-updater timer refreshed from v1.0.0"
check "no temp file is left" bash -c '! ls -A "$1" | grep -q "\.new\."' _ "$TELEMETRY_UNIT_DIR"
fin_run || fail "finish failed" "$(tail -n 6 "$out")"
check "an up-to-date timer is left alone, quietly" bash -c '! grep -q "timer refreshed" "$1"' _ "$out"
if command -v systemd-analyze >/dev/null 2>&1; then
    printf '[Timer]\nOnBootSec=banana\n' >"$fin/service/autoupdate.timer"
    fin_run || fail "a broken release timer failed the finish" "$(tail -n 6 "$out")"
    check "a timer systemd refuses isn't installed" grep -qx 'OnBootSec=2min' "$tmr"
    check "and it says so" has "autoupdate.timer doesn't verify; the installed timer is left as it is"
fi
rm -f "$tmr"; ln -s /etc/hostname "$tmr"
printf '[Timer]\nOnBootSec=3min\nOnUnitActiveSec=1h\nUnit=telemetry-autoupdate.service\n' >"$fin/service/autoupdate.timer"
fin_run || fail "a linked timer failed the finish" "$(tail -n 6 "$out")"
check "a linked timer isn't written through" test -L "$tmr"
check "/etc/hostname untouched by the timer" bash -c '! grep -q "OnBootSec" /etc/hostname'
rm -f "$tmr" "$fin/service/autoupdate.timer"

echo "== update.sh: only the argument and the tag lookup set target (OPS-107)"
# A Windows-only loop named "target" replaced the release tag with a file path, so every unattended Windows
# update was refused as "older than" the installed release. The Windows branch can't run here; this keeps
# any other line from assigning the tag.
n_assign="$(grep -cE '^[[:space:]]*(for[[:space:]]+target[[:space:]]|target=|read[^#]*[[:space:]]target([[:space:]]|$))' "$SRC/update.sh")"
check "exactly two lines set target (the argument, and the newest-tag lookup)" test "$n_assign" = 2
check "the tag is checked again just before it is used" grep -q 'the release tag changed during the run' "$SRC/update.sh"
check "the Windows ACL loop uses its own variable" grep -q 'for aclpath in "$(dirname "$SIGNERS")" "$SIGNERS"' "$SRC/update.sh"

echo
if [ "$FAILS" -gt 0 ]; then echo "UPDATE CHECKS FAILED: $FAILS failure(s), $CHECKS passed" >&2; exit 1; fi
echo "UPDATE CHECKS PASSED: $CHECKS checks"
