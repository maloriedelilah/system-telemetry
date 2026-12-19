#!/usr/bin/env bash
# tests/test_llama_key.sh: llama-key.sh (OPS-197) saves a llama-server key where only telemetry's run user
# can read it, and refuses everything else with nothing changed. Needs root: sudo bash tests/test_llama_key.sh
set -Eeuo pipefail
export LC_ALL=C
cd "$(dirname "$0")/.."
SRC="$PWD"
FAILS=0; CHECKS=0
fail() { printf '!!! %s\n    %s\n' "$1" "$2" >&2; FAILS=$((FAILS + 1)); }
check() { local name="$1"; shift; if "$@"; then CHECKS=$((CHECKS + 1)); else fail "$name" "ran: $*"; fi; }

if [ "$(id -u)" != 0 ]; then echo "test_llama_key.sh needs root: sudo bash tests/test_llama_key.sh" >&2; exit 1; fi
work="$(mktemp -d)"; out="$(mktemp)"
USER_T="tlmkey$$"
trap 'rm -rf "$work" "$out"; userdel "$USER_T" 2>/dev/null || true' EXIT
useradd --system --no-create-home --shell /usr/sbin/nologin "$USER_T"
box="$work/box"
mkdir -p "$box/secrets"
cp "$SRC/llama-key.sh" "$box/"
chmod 0755 "$work" "$box"
chown "root:$(id -gn "$USER_T")" "$box/secrets"; chmod 0750 "$box/secrets"
printf 'pane-token-FAKE' > "$box/secrets/pane_token"; chown "$USER_T" "$box/secrets/pane_token"; chmod 0400 "$box/secrets/pane_token"
KEY="sk-llama-FAKE-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
key="$box/secrets/llama_sally.key"
run() { bash "$box/llama-key.sh" "$@" >"$out" 2>&1; }
has() { grep -q -- "$1" "$out"; }

echo "== saving a key"
check "saved from stdin" bash -c 'printf "%s\n" "$1" | bash "$2" sally --stdin >/dev/null 2>&1' _ "$KEY" "$box/llama-key.sh"
check "the file holds exactly the key" test "$(cat "$key")" = "$KEY"
check "0400" test "$(stat -c %a "$key")" = 400
check "owned by the run user (the Pane token's owner)" test "$(stat -c %U "$key")" = "$USER_T"
check "the run user can read it" runuser -u "$USER_T" -- test -r "$key"
check "no temp file left behind" bash -c '! ls -A "$1" | grep -q "^\.llama_"' _ "$box/secrets"
printf '%s\n' "$KEY-2" | run sally --stdin
check "saving again replaces it" test "$(cat "$key")" = "$KEY-2"
check "it says LLAMA_METRICS doesn't list sally yet" has "isn't in LLAMA_METRICS"
printf 'LLAMA_METRICS=chandra=http://127.0.0.1:1235,sally=http://127.0.0.1:1234\n' > "$box/.env"
printf '%s\n' "$KEY" | run sally --stdin
check "...and doesn't once it does" bash -c '! grep -q "isn.t in LLAMA_METRICS" "$1"' _ "$out"
check "the key is never printed" bash -c '! grep -q -- "$1" "$2"' _ "$KEY" "$out"

echo "== refusals change nothing"
before="$(cat "$key")"
for bad in "" "short" "has space inside key" "$(head -c 600 /dev/zero | tr '\0' x)"; do
    printf '%s\n' "$bad" | run sally --stdin && fail "a bad key was accepted" "${#bad} chars" || CHECKS=$((CHECKS + 1))
    check "still the old key after a bad one (${#bad} chars)" test "$(cat "$key")" = "$before"
done
for args in "Sally --stdin" "../x --stdin" "sally --wat" "sally --stdin extra" ""; do
    # shellcheck disable=SC2086
    printf 'sk-llama-FAKE-aaaaaaaaaa\n' | run $args && fail "bad arguments accepted" "$args" || CHECKS=$((CHECKS + 1))
done
check "nothing new appeared in secrets/" test "$(ls -A "$box/secrets" | sort | tr '\n' ' ')" = "llama_sally.key pane_token "
check "the run user can't run it" bash -c '! printf "sk-llama-FAKE-aaaaaaaaaa\n" | runuser -u "$1" -- bash "$2" sally --stdin >/dev/null 2>&1' _ "$USER_T" "$box/llama-key.sh"

echo "== a secrets/ that isn't install.sh's"
chmod 0770 "$box/secrets"
printf '%s\n' "$KEY" | run chandra --stdin && fail "wrote into a group-writable secrets/" "" || CHECKS=$((CHECKS + 1))
check "said so" has "isn't install.sh's"
check "and wrote nothing" test ! -e "$box/secrets/llama_chandra.key"
chmod 0750 "$box/secrets"
chown "$USER_T" "$box/secrets"
printf '%s\n' "$KEY" | run chandra --stdin && fail "wrote into a run-user-owned secrets/" "" || CHECKS=$((CHECKS + 1))
chown root "$box/secrets"
mv "$box/secrets/pane_token" "$work/token.bak"
printf '%s\n' "$KEY" | run chandra --stdin && fail "wrote with no Pane token to take the owner from" "" || CHECKS=$((CHECKS + 1))
check "wrote nothing without a run user" test ! -e "$box/secrets/llama_chandra.key"
mv "$work/token.bak" "$box/secrets/pane_token"

echo "== a planted name"
ln -s /etc/shadow "$box/secrets/llama_chandra.key"
shadow_before="$(stat -c '%U %a' /etc/shadow)"
printf '%s\n' "$KEY" | run chandra --stdin
check "the link was replaced by a plain file" bash -c '[ -f "$1" ] && [ ! -L "$1" ]' _ "$box/secrets/llama_chandra.key"
check "/etc/shadow untouched" test "$(stat -c '%U %a' /etc/shadow)" = "$shadow_before"
mkdir "$box/secrets/llama_six.key"
printf '%s\n' "$KEY" | run six --stdin
check "a directory at the name is replaced too" bash -c '[ -f "$1" ] && [ "$(cat "$1")" = "$2" ]' _ "$box/secrets/llama_six.key" "$KEY"

echo "== removing"
run chandra --remove
check "--remove deletes it" test ! -e "$box/secrets/llama_chandra.key"
check "--remove of nothing is fine" run chandra --remove

echo
echo "$CHECKS checks passed, $FAILS failed"
[ "$FAILS" -eq 0 ]
