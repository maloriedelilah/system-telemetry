#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# install.sh — interactive installer. Runs identically on Linux and on Windows
# via Git Bash / msys. Run it after update.sh on a fresh checkout (README, First install):
#
#     cd /opt/telemetry        (or  cd /c/telemetry  in Git Bash)
#     ./install.sh             # first run: prompts and writes .env
#     ./install.sh --reconfigure   # re-prompt and overwrite .env
#
# Fleet mode (Linux, no questions; pane's telemetry-install.sh uses it, OPS-47):
#
#     sudo ./install.sh --profile host|gpu|vm --pane-url http://<pane>:8427 \
#         [--models llamaserver=URL[,URL] | --models ollama=URL] [--run-user telemetry] [--token-stdin] [--sites]
#
#   host  CPU/RAM/disk (psutil + hwmon)       gpu  host + NVIDIA       vm  host, for VMs (no sensors)
#   MQTT is off in every profile (fleet boxes report to Pane only). The profile always
#   rewrites .env, so rerunning the same command puts a box that drifted back on the standard.
#   --run-user   the account the service runs as (created as a system user if missing);
#                default: the account that ran sudo.
#   --token-stdin  read this box's Pane token (from pane's add-box.sh) on stdin and save it
#                  to secrets/pane_token, 0400, owned by the run user.
#   --sites        also probe the public sites in sites.txt (TELEMETRY_SITES=1; pane only, OPS-59).
#   --no-sites     turn them off. With neither, the box keeps what its .env already says, so a rerun
#                  (or --reconfigure) never quietly stops pane probing the sites.
#   --postgres     also read this box's Postgres (TELEMETRY_POSTGRES=1; dbserver and dbserver-2, OPS-61).
#                  It needs the telemetry role and pg_hba line first (README, "Postgres").
#   --no-postgres  turn it off. With neither, the box keeps what its .env already says.
#   --inbox site:uid[:kind+kind]  give a site on this box an inbox (OPS-147, Linux): the folder
#                  /var/lib/telemetry/inbox/<site>, owned by uid with the run user's group, mode 2770,
#                  for the site's container to bind-mount. Telemetry sends what the site writes there
#                  with this box's token, so the site holds none. Repeat for each site; the kinds, when
#                  given, are the only security event kinds taken from it. TELEMETRY_INBOX in .env.
#   --no-inbox     drop every inbox from .env (the folders are left). With neither, .env's are kept.
#   The install dir must be root's in fleet mode, as update.sh requires: secrets/ is safe only
#   inside a directory the run user can't rearrange.
#
# Either mode (OPS-75):
#   --ring canary|main|off   how this box takes new releases on its own (TELEMETRY_UPDATE_RING):
#                canary at once, main once promoted and 24 h old, off never. With no --ring the box
#                keeps what its .env says (main when it says nothing).
#   Every run also puts the trusted release keys (allowed_signers) and the self-updater
#   (autoupdate.sh) outside the checkout, with an hourly timer (Linux) or SYSTEM task (Windows).
#   A rerun keeps the run user the installed unit already has unless --run-user says otherwise.
#
# First run with no .env: prompts for MQTT, roles, and model source, writes
# .env, builds the venv, and registers the service. Re-running with an existing
# .env keeps your config and just (re)builds the venv + service.
#
# Linux  -> venv + systemd service & timer (single-shot every 30s).
# Windows-> venv + NSSM service (long-running loop), started as LocalSystem.
#           The venv makes a run-as-user account unnecessary.
# ---------------------------------------------------------------------------
set -euo pipefail
# Every pattern here ([!-~], [0-9], [a-z]) means ASCII. Under a locale such as en_US.UTF-8, bash's
# =~ takes ranges from the collation order instead, and [!-~] then refused every real Pane token
# (Nov 13, the first box after pane). Assigning LC_ALL makes bash switch locale right here.
export LC_ALL=C

SERVICE_NAME="system-telemetry"
INSTALL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TTY_R="${TELEMETRY_TTY_R:-/dev/tty}"      # terminal for reading answers (overridable for tests)
TTY_W="${TELEMETRY_TTY_W:-/dev/tty}"      # terminal for writing prompts
RECONFIGURE=0
PROFILE="" PANE_URL_ARG="" MODELS_ARG="" RUN_USER_ARG="" TOKEN_STDIN=0 SITES="" RING="" POSTGRES="" INBOX="" INBOX_SET=""
# Where the updater pieces go; overridable for the tests (same names update.sh and autoupdate.sh use).
UNIT_DIR="${TELEMETRY_UNIT_DIR:-/etc/systemd/system}"
SBIN_DIR="${TELEMETRY_SBIN:-/usr/local/sbin}"
ORIG_ARGS=("$@")

say()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m  %s\n' "$*" >&2; }
die()  { printf '\033[1;31mxx\033[0m  %s\n' "$*" >&2; exit 1; }
# The house error format, for fleet mode: what was tried, expected, got, what to do next.
report() {
    printf '\n\033[1;31m!!! %s\033[0m\n    Did:      %s\n    Expected: %s\n    Got:      %s\n    Next:     %s\n' \
        "$1" "$2" "$3" "$4" "$5" >&2
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --reconfigure) RECONFIGURE=1; shift ;;
        --profile)     PROFILE="${2:-}"; shift 2 || shift ;;
        --pane-url)    PANE_URL_ARG="${2:-}"; shift 2 || shift ;;
        --models)      MODELS_ARG="${2:-}"; shift 2 || shift ;;
        --run-user)    RUN_USER_ARG="${2:-}"; shift 2 || shift ;;
        --token-stdin) TOKEN_STDIN=1; shift ;;
        --sites)       SITES=1; shift ;;
        --no-sites)    SITES=0; shift ;;
        --postgres)    POSTGRES=1; shift ;;
        --no-postgres) POSTGRES=0; shift ;;
        --inbox)       INBOX="${INBOX:+$INBOX,}${2:-}"; INBOX_SET=1; shift 2 || shift ;;
        --no-inbox)    INBOX=""; INBOX_SET=0; shift ;;
        --ring)        RING="${2:-}"; shift 2 || shift ;;
        *) report "unknown argument" "read the command line" \
               "--reconfigure, or --profile host|gpu|vm --pane-url URL [--models ...] [--run-user NAME] [--token-stdin] [--sites], and --ring canary|main|off" \
               "'$1'" "check the command (the header of install.sh lists the options). Nothing was changed."
           exit 2 ;;
    esac
done

case "$(uname -s)" in
    Linux*)               OS=linux ;;
    MINGW*|MSYS*|CYGWIN*) OS=windows ;;
    *) die "Unsupported OS: $(uname -s)" ;;
esac

# ---------------------------------------------------------------------------
# Linux: /opt + systemd need root. Re-exec under sudo, keeping the tty so
# prompts still work.
# ---------------------------------------------------------------------------
if [[ "$OS" == linux && "$INSTALL_DIR" == /opt/* && "$(id -u)" -ne 0 ]]; then
    say "Re-executing under sudo for /opt + systemd…"
    if [[ -n "$PROFILE" ]]; then exec sudo -E bash "$INSTALL_DIR/install.sh" "${ORIG_ARGS[@]}"; fi
    exec sudo -E bash "$INSTALL_DIR/install.sh" "${ORIG_ARGS[@]}" </dev/tty
fi

# ---------------------------------------------------------------------------
# Windows: NSSM self-elevates (UAC) for `nssm install`, but `nssm start`
# silently fails from a non-elevated Git Bash, leaving the service
# registered-but-stopped. Hard-require an elevated shell and fail fast. The
# LocalService hive (S-1-5-19) is readable only when elevated — a check that
# does not depend on the Server service the way `net session` does.
# ---------------------------------------------------------------------------
if [[ "$OS" == windows ]] && ! reg query 'HKU\S-1-5-19' >/dev/null 2>&1; then
    die "Administrator privileges required. Re-run from an ELEVATED Git Bash (right-click Git Bash, then 'Run as administrator'). NSSM needs admin to register AND start the service."
fi

say "Detected OS: $OS"
say "Install dir: $INSTALL_DIR"

# ---------------------------------------------------------------------------
# Interactive prompt helpers (read the real terminal, not piped stdin).
# ---------------------------------------------------------------------------
# Prompts are written to FD 4, answers read from FD 3 — both bound to the
# terminal once (see write_env). Opening once and reading sequentially is the
# correct behavior for /dev/tty and keeps the flow testable.
ask() {  # ask <prompt> [default] -> echoes answer (or default)
    local prompt="$1" default="${2:-}" ans
    if [[ -n "$default" ]]; then printf '%s [%s]: ' "$prompt" "$default" >&4
    else printf '%s: ' "$prompt" >&4; fi
    read -r ans <&3 || ans=""
    echo "${ans:-$default}"
}
ask_secret() {  # ask_secret <prompt> -> echoes answer, no echo to terminal
    local prompt="$1" ans
    printf '%s: ' "$prompt" >&4
    read -rs ans <&3 || ans=""
    printf '\n' >&4
    echo "$ans"
}
ask_yn() {  # ask_yn <prompt> [y|n] -> returns 0 for yes
    local prompt="$1" default="${2:-y}" ans hint="[Y/n]"
    [[ "$default" == n ]] && hint="[y/N]"
    printf '%s %s: ' "$prompt" "$hint" >&4
    read -r ans <&3 || ans=""
    ans="${ans:-$default}"
    [[ "$ans" =~ ^[Yy] ]]
}

write_env() {
    exec 3<"$TTY_R" 4>"$TTY_W"     # bind terminal once for the whole prompt flow
    say "Let's configure this box. Press Enter to accept [defaults]."
    printf '\n' >&4

    local MQTT_HOST MQTT_PORT MQTT_USER MQTT_PASS HOSTNAME_FRIENDLY PANE_URL
    MQTT_HOST="$(ask 'MQTT broker host ("none" = no MQTT, Pane only)' '192.168.68.76')"
    if [[ "$MQTT_HOST" == none ]]; then
        # MQTT_HOST= (empty) turns the MQTT output off; no broker questions.
        MQTT_HOST="" MQTT_PORT=1883 MQTT_USER="" MQTT_PASS=""
    else
        MQTT_PORT="$(ask 'MQTT broker port' '1883')"
        MQTT_USER="$(ask 'MQTT username' 'gpu-telemetry')"
        while :; do
            MQTT_PASS="$(ask_secret 'MQTT password')"
            [[ -n "$MQTT_PASS" ]] && break
            printf '  password cannot be empty\n' >&4
        done
    fi
    PANE_URL="$(ask 'Pane URL, e.g. http://100.92.61.42:8427 (blank = no Pane; the token goes in a file, see README)' '')"
    HOSTNAME_FRIENDLY="$(ask 'Friendly host name (blank = OS hostname)' '')"

    # Roles
    local NVIDIA=0 LHM=0 LHM_GPUS=0 LHM_URL="http://localhost:8085/data.json" LHM_INC="" HOST_STATS=0
    if ask_yn 'Collect NVIDIA GPU metrics (nvidia-smi)?' y; then NVIDIA=1; fi
    if [[ "$OS" == windows ]]; then
        if ask_yn 'Collect host stats via LibreHardwareMonitor?' y; then
            LHM=1
            LHM_URL="$(ask 'LibreHardwareMonitor JSON URL' "$LHM_URL")"
            if ask_yn 'Include non-NVIDIA GPUs from LHM (e.g. Arc)?' n; then
                LHM_GPUS=1
                LHM_INC="$(ask 'GPU-name substring to include (blank = all)' 'Arc')"
            fi
        fi
    else
        # LibreHardwareMonitor is Windows-only; Linux host stats come from psutil.
        if ask_yn 'Collect host CPU/RAM/disk stats (psutil + lm-sensors)?' y; then
            HOST_STATS=1
        fi
    fi

    # Model source
    local MODEL_SOURCE MODEL_URL MODEL_PATH="/api/v0/models" MODEL_FILTER=""
    while :; do
        MODEL_SOURCE="$(ask 'Loaded-model labels source — ollama / lmstudio / docker / llamaserver / none' 'none')"
        case "$MODEL_SOURCE" in ollama|lmstudio|docker|llamaserver|none) break ;; esac
        printf '  enter one of: ollama, lmstudio, docker, llamaserver, none\n' >&4
    done
    case "$MODEL_SOURCE" in
        ollama)
            MODEL_URL="$(ask 'Ollama API URL' 'http://127.0.0.1:11434')"
            MODEL_PATH="/api/ps" ;;
        lmstudio)
            MODEL_URL="$(ask 'LM Studio API URL' 'http://127.0.0.1:1234')"
            MODEL_PATH="/api/v0/models"
            MODEL_FILTER="$(ask 'Model-name filter, keeps only local models (blank = all)' '')" ;;
        docker)
            # Reads `docker ps`/`docker inspect`: the service user must be in the docker group.
            MODEL_URL="http://127.0.0.1:11434"
            MODEL_FILTER="$(ask 'Model-name filter, keeps only matching models (blank = all)' '')" ;;
        llamaserver)
            # llama.cpp llama-server; one base URL per instance, comma-separated.
            MODEL_URL="$(ask 'llama-server base URL(s), comma-separated' 'http://127.0.0.1:1234,http://127.0.0.1:1235')"
            MODEL_FILTER="$(ask 'Model-name filter, keeps only matching models (blank = all)' '')" ;;
        none) MODEL_URL="http://127.0.0.1:11434" ;;
    esac

    # Loop cadence: Windows service loops; Linux timer handles cadence.
    local LOOP=""
    [[ "$OS" == windows ]] && LOOP=30

    exec 3<&- 4>&-                  # release the terminal
    umask 077   # .env holds the MQTT password (the Pane token is never in .env)
    # A fresh temp file, then mv: mv replaces whatever .env is (even a symlink) instead of
    # writing through it.
    local tmp
    tmp="$(mktemp "$INSTALL_DIR/.env.XXXXXX")"
    cat > "$tmp" <<ENV
# system-telemetry config — generated by install.sh. Never commit this file.
MQTT_HOST=$MQTT_HOST
MQTT_PORT=$MQTT_PORT
MQTT_USER=$MQTT_USER
MQTT_PASS=$MQTT_PASS
MQTT_DISCOVERY_PREFIX=homeassistant

# Pane (empty = off). The token is NOT here: it lives in PANE_TOKEN_FILE
# (default: secrets/pane_token under the install dir on Linux; see README).
PANE_URL=$PANE_URL

TELEMETRY_HOST_NAME=$HOSTNAME_FRIENDLY

TELEMETRY_NVIDIA=$NVIDIA
TELEMETRY_LHM=$LHM
LHM_GPUS=$LHM_GPUS
LHM_URL=$LHM_URL
LHM_GPU_INCLUDE=$LHM_INC
TELEMETRY_HOST=$HOST_STATS
TELEMETRY_SITES=$SITES
TELEMETRY_POSTGRES=$POSTGRES
TELEMETRY_INBOX=$INBOX

MODEL_SOURCE=$MODEL_SOURCE
MODEL_API_URL=$MODEL_URL
MODEL_API_PATH=$MODEL_PATH
MODEL_FILTER=$MODEL_FILTER

LOOP_INTERVAL=$LOOP
DEBUG=0
ENV
    mv -f -T "$tmp" "$INSTALL_DIR/.env"
    say "Wrote $INSTALL_DIR/.env"
}

# ---------------------------------------------------------------------------
# Fleet mode: validate the arguments before anything changes.
# ---------------------------------------------------------------------------
MODEL_SOURCE_F=none MODEL_URL_F="http://127.0.0.1:11434" MODEL_PATH_F="/api/v0/models"
if [[ -n "$PROFILE" ]]; then
    if [[ "$OS" != linux ]]; then
        report "fleet mode is Linux-only" "read --profile" "a Linux box" "$OS" \
            "on Windows, run ./install.sh with no options and answer the questions. Nothing was changed."
        exit 2
    fi
    case "$PROFILE" in host|gpu|vm) ;; *)
        report "unknown profile" "read --profile" "host, gpu or vm" "'$PROFILE'" "pick one of the three. Nothing was changed."
        exit 2 ;;
    esac
    # Same rule as telemetry/pane.py: scheme and host[:port] only. No userinfo (a token there
    # would end up in logs), no path, query or fragment.
    if [[ ! "$PANE_URL_ARG" =~ ^https?://[A-Za-z0-9.:-]+$ ]]; then
        report "not a Pane URL" "read --pane-url" "http://<pane's tailnet address>:8427 (no user@, no path)" \
            "'${PANE_URL_ARG:0:60}'" "copy the URL add-box.sh printed on pane. Nothing was changed."
        exit 2
    fi
    if [[ -n "$MODELS_ARG" ]]; then
        case "$MODELS_ARG" in
            llamaserver=*) MODEL_SOURCE_F=llamaserver; MODEL_URL_F="${MODELS_ARG#llamaserver=}" ;;
            ollama=*)      MODEL_SOURCE_F=ollama; MODEL_URL_F="${MODELS_ARG#ollama=}"; MODEL_PATH_F="/api/ps" ;;
            *) report "unknown --models" "read --models" "llamaserver=URL[,URL] or ollama=URL" "'$MODELS_ARG'" \
                   "fix the option. Nothing was changed."
               exit 2 ;;
        esac
        if [[ ! "$MODEL_URL_F" =~ ^https?://[A-Za-z0-9.:-]+(,https?://[A-Za-z0-9.:-]+)*$ ]]; then
            report "bad model URL" "read --models" "http://host:port (comma-separated for several)" "'$MODEL_URL_F'" \
                "fix the option. Nothing was changed."
            exit 2
        fi
    fi
    if [[ -n "$RUN_USER_ARG" && ! "$RUN_USER_ARG" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
        report "bad --run-user" "read --run-user" "a Linux user name, e.g. telemetry" "'$RUN_USER_ARG'" \
            "fix the option. Nothing was changed."
        exit 2
    fi
    # --run-user exists to keep the pusher away from root; root would undo that (Errata, OPS-47 Low).
    if [[ -n "$RUN_USER_ARG" ]] && id -u "$RUN_USER_ARG" >/dev/null 2>&1 && [[ "$(id -u "$RUN_USER_ARG")" == 0 ]]; then
        report "--run-user can't be root" "read --run-user" "an unprivileged account, e.g. telemetry" \
            "'$RUN_USER_ARG' (uid 0)" "use --run-user telemetry (created if missing). Nothing was changed."
        exit 2
    fi
    # The same check update.sh makes (Errata, OPS-47 Low): a run user that owned the install dir
    # could swap secrets/ itself for a link between our check and our chown.
    for p in "$INSTALL_DIR" "$INSTALL_DIR/.git"; do
        if [[ -e "$p" && "$(stat -c %u "$p")" != 0 ]]; then
            report "the install dir isn't root's" "stat -c %U $p" "owned by root (fleet mode keeps the token here)" \
                "owned by $(stat -c %U "$p")" "if nobody changed it on purpose, find out who did; then: chown root:root $p, and run this again. Nothing was changed."
            exit 2
        fi
    done
elif [[ -n "$SITES" ]]; then
    report "--sites/--no-sites are for fleet mode" "read the options" "--profile ... --sites" "--sites or --no-sites without --profile" \
        "add --profile (the interactive install keeps whatever .env says). Nothing was changed."
    exit 2
elif [[ -n "$INBOX_SET" ]]; then
    report "--inbox/--no-inbox are for fleet mode" "read the options" "--profile ... --inbox site:uid" "--inbox or --no-inbox without --profile" \
        "add --profile (the interactive install keeps whatever .env says). Nothing was changed."
    exit 2
elif [[ -n "$POSTGRES" ]]; then
    report "--postgres/--no-postgres are for fleet mode" "read the options" "--profile ... --postgres" "--postgres or --no-postgres without --profile" \
        "add --profile (the interactive install keeps whatever .env says). Nothing was changed."
    exit 2
fi
# With neither --sites nor --no-sites, keep what .env says now (Errata, OPS-59 Blocker: a rerun or
# --reconfigure dropped it, and pane stopped probing every site with nothing to say so).
if [[ -z "$SITES" ]]; then
    SITES=0
    grep -qsx 'TELEMETRY_SITES=1' "$INSTALL_DIR/.env" && SITES=1
fi
# The same for Postgres (OPS-61): a rerun or --reconfigure must never quietly stop dbserver reporting.
if [[ -z "$POSTGRES" ]]; then
    POSTGRES=0
    grep -qsx 'TELEMETRY_POSTGRES=1' "$INSTALL_DIR/.env" && POSTGRES=1
fi
# The inboxes (OPS-147): with no --inbox or --no-inbox, keep .env's, so a rerun never quietly cuts a
# site off from Pane. Each entry is site:uid[:kind+kind]; a uid of 0 is refused (a root-owned inbox
# would let the site's files pass as root's).
INBOX_RE='^[a-z0-9][a-z0-9-]{0,39}:[1-9][0-9]{0,9}(:[a-z0-9_]{1,40}(\+[a-z0-9_]{1,40})*)?$'
if [[ -z "$INBOX_SET" ]]; then
    INBOX="$( (grep -sE '^TELEMETRY_INBOX=' "$INSTALL_DIR/.env" || true) | tail -n 1 | sed 's/^TELEMETRY_INBOX=//')"
fi
if [[ -n "$INBOX" ]]; then
    seen_sites=" "
    IFS=',' read -r -a inbox_entries <<<"$INBOX"
    for e in "${inbox_entries[@]}"; do
        if [[ ! "$e" =~ $INBOX_RE ]]; then
            report "bad --inbox" "read --inbox (or TELEMETRY_INBOX in .env)" "site:uid or site:uid:kind+kind, e.g. amazonapi:10001:failed_signin+code_reuse" \
                "'${e:0:80}'" "fix it: site is a-z, 0-9 and -, uid a number above 0, kinds a-z, 0-9 and _. Nothing was changed."
            exit 2
        fi
        site="${e%%:*}"
        if [[ "$seen_sites" == *" $site "* ]]; then
            report "a site has two inboxes" "read --inbox" "each site once" "'$site' twice" "keep one. Nothing was changed."
            exit 2
        fi
        seen_sites+="$site "
    done
fi
# The update ring (OPS-75): only these three words. With no --ring, what .env says now is kept,
# so a fleet-mode rewrite never quietly moves a canary back to main.
if [[ -n "$RING" && ! "$RING" =~ ^(canary|main|off)$ ]]; then
    report "unknown --ring" "read --ring" "canary, main or off" "'${RING:0:40}'" "pick one of the three. Nothing was changed."
    exit 2
fi
if [[ -z "$RING" ]]; then
    RING="$(grep -sE '^TELEMETRY_UPDATE_RING=(canary|main|off)[[:space:]]*$' "$INSTALL_DIR/.env" | tail -n 1 | sed 's/^[^=]*=//; s/[[:space:]]*$//' || true)"
fi

# The token, read now (before anything changes) so a bad paste stops the run cleanly.
TOKEN=""
if [[ "$TOKEN_STDIN" -eq 1 ]]; then
    IFS= read -r TOKEN || true
    TOKEN="${TOKEN%$'\r'}"
    if [[ ! "$TOKEN" =~ ^[!-~]{20,512}$ ]]; then
        report "that isn't a Pane token" "read the token on stdin" \
            "one line of printable characters with no spaces (pane's add-box.sh prints it)" \
            "${#TOKEN} character(s) that don't fit" "paste the token add-box.sh printed, on its own. Nothing was changed."
        exit 2
    fi
fi

write_env_profile() {
    local nvidia=0
    [[ "$PROFILE" == gpu ]] && nvidia=1
    umask 077
    local tmp
    tmp="$(mktemp "$INSTALL_DIR/.env.XXXXXX")"   # then mv, as in write_env
    cat > "$tmp" <<ENV
# system-telemetry config: written by install.sh --profile $PROFILE (fleet mode). Rerun the same
# command to restore it; hand edits are overwritten. Never commit this file.
MQTT_HOST=
MQTT_PORT=1883
MQTT_USER=
MQTT_PASS=
MQTT_DISCOVERY_PREFIX=homeassistant

# Pane. The token is NOT here: it lives in secrets/pane_token (PANE_TOKEN_FILE).
PANE_URL=$PANE_URL_ARG

TELEMETRY_HOST_NAME=

TELEMETRY_NVIDIA=$nvidia
TELEMETRY_LHM=0
LHM_GPUS=0
LHM_URL=http://localhost:8085/data.json
LHM_GPU_INCLUDE=
TELEMETRY_HOST=1
TELEMETRY_SITES=$SITES
TELEMETRY_POSTGRES=$POSTGRES
TELEMETRY_INBOX=$INBOX

MODEL_SOURCE=$MODEL_SOURCE_F
MODEL_API_URL=$MODEL_URL_F
MODEL_API_PATH=$MODEL_PATH_F
MODEL_FILTER=

LOOP_INTERVAL=
DEBUG=0
ENV
    mv -f -T "$tmp" "$INSTALL_DIR/.env"
    say "Wrote $INSTALL_DIR/.env (profile $PROFILE)"
    if [[ "$SITES" == 1 ]]; then say "Site probes are on (TELEMETRY_SITES=1). --no-sites turns them off."; fi
    if [[ "$POSTGRES" == 1 ]]; then say "Postgres readings are on (TELEMETRY_POSTGRES=1). --no-postgres turns them off."; fi
    if [[ -n "$INBOX" ]]; then say "Site inboxes: ${INBOX//,/, } (TELEMETRY_INBOX). --no-inbox drops them."; fi
}

# ---------------------------------------------------------------------------
# .env: prompt on first run or --reconfigure; otherwise keep existing.
# ---------------------------------------------------------------------------
if [[ -n "$PROFILE" ]]; then
    write_env_profile
elif [[ ! -f "$INSTALL_DIR/.env" || "$RECONFIGURE" -eq 1 ]]; then
    write_env
else
    say "Existing .env found — keeping it (run ./install.sh --reconfigure to change)."
    # Safety: Windows loop service needs LOOP_INTERVAL set.
    if [[ "$OS" == windows ]] && ! grep -qE '^LOOP_INTERVAL=[0-9]' "$INSTALL_DIR/.env"; then
        warn "LOOP_INTERVAL blank in .env — setting 30 (Windows loop mode)."
        tmp="$INSTALL_DIR/.env.tmp"
        sed 's/^LOOP_INTERVAL=.*/LOOP_INTERVAL=30/' "$INSTALL_DIR/.env" > "$tmp"
        mv "$tmp" "$INSTALL_DIR/.env"
    fi
fi

# The ring goes in .env as one line, replacing any earlier one; with none set, .env says nothing and
# autoupdate.sh treats that as main.
if [[ -n "$RING" ]]; then
    (
        umask 077
        tmp="$(mktemp "$INSTALL_DIR/.env.XXXXXX")"
        grep -v '^TELEMETRY_UPDATE_RING=' "$INSTALL_DIR/.env" > "$tmp" || true
        printf 'TELEMETRY_UPDATE_RING=%s\n' "$RING" >> "$tmp"
        mv -f "$tmp" "$INSTALL_DIR/.env"
    )
    say "Update ring: $RING (TELEMETRY_UPDATE_RING in .env)."
fi

# pip's input: the hashed lock when the checkout has one (OPS-75), requirements.txt otherwise.
PIP_REQ=(-r "$INSTALL_DIR/requirements.txt")
[[ -f "$INSTALL_DIR/requirements.lock" ]] && PIP_REQ=(--require-hashes --no-deps -r "$INSTALL_DIR/requirements.lock")

# ---------------------------------------------------------------------------
# The trusted release keys and the self-updater (OPS-75). They live outside the checkout, so a
# release can't change what judges releases or rolls them back: only a person running install.sh
# (or, for the keys, a release signed by a key the box already trusts) moves them.
# ---------------------------------------------------------------------------
place_updater_linux() {
    local signers="${TELEMETRY_ALLOWED_SIGNERS:-/etc/telemetry/allowed_signers}"
    local hb="${TELEMETRY_UPDATER_HEARTBEAT_DIR:-/var/lib/telemetry/heartbeat}"
    if [[ -f "$INSTALL_DIR/allowed_signers" ]] && grep -qE '^[^#[:space:]]' "$INSTALL_DIR/allowed_signers"; then
        mkdir -p "$(dirname "$signers")"
        install -o root -g root -m 0644 "$INSTALL_DIR/allowed_signers" "$signers"
        say "Trusted release keys: $(grep -cE '^[^#[:space:]]' "$signers") in $signers."
    else
        warn "No release keys in $INSTALL_DIR/allowed_signers: $signers left as it is."
    fi
    if [[ ! -f "$INSTALL_DIR/autoupdate.sh" ]]; then
        warn "No autoupdate.sh in this release: no self-updater installed."
        return 0
    fi
    install -o root -g root -m 0755 "$INSTALL_DIR/autoupdate.sh" "$SBIN_DIR/telemetry-autoupdate"
    # The parent too, explicitly. GNU install -d makes missing parents 0755, but other implementations
    # (Ubuntu's Rust coreutils) apply this script's umask (077), and a root-only /var/lib/telemetry
    # hides the folder from the service's run user (OPS-109, pane).
    # The default parent is telemetry's own and is set every time (that also repairs a 0700 one). An
    # overridden folder's parent may belong to something else: it's only created when missing, never
    # re-owned (Errata, OPS-109 Low).
    if [[ "$hb" == /var/lib/telemetry/heartbeat ]]; then
        install -d -o root -g root -m 0755 /var/lib/telemetry
    elif [[ ! -d "$(dirname "$hb")" ]]; then
        install -d -o root -g root -m 0755 "$(dirname "$hb")"
    fi
    install -d -o root -g root -m 0755 "$hb"
    sed -e "s#__INSTALL_DIR__#$INSTALL_DIR#g" "$INSTALL_DIR/service/autoupdate.service" > "$UNIT_DIR/telemetry-autoupdate.service"
    cp "$INSTALL_DIR/service/autoupdate.timer" "$UNIT_DIR/telemetry-autoupdate.timer"
    if [[ "${TELEMETRY_SKIP_SERVICE:-0}" != 1 ]]; then
        systemctl daemon-reload
        systemctl enable --now telemetry-autoupdate.timer
    fi
    say "Self-updater: $SBIN_DIR/telemetry-autoupdate, hourly (telemetry-autoupdate.timer); ring ${RING:-main}."
}

# ===========================================================================
# LINUX — venv + systemd
# ===========================================================================
if [[ "$OS" == linux ]]; then
    # A rerun keeps the run user the installed unit already has; only --run-user changes it
    # (keystone, Nov 18: a bare rerun moved the service from telemetry to the sudo user).
    UNIT_USER=""
    if [[ -f "$UNIT_DIR/${SERVICE_NAME}.service" ]]; then
        UNIT_USER="$(sed -n 's/^User=//p' "$UNIT_DIR/${SERVICE_NAME}.service" | tail -n 1)"
        # Only a real, unprivileged account: root is what --run-user exists to avoid (OPS-47).
        if ! [[ "$UNIT_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || ! id -u "$UNIT_USER" >/dev/null 2>&1 \
           || [[ "$(id -u "$UNIT_USER")" == 0 ]]; then
            UNIT_USER=""
        fi
    fi
    RUN_USER="${RUN_USER_ARG:-${UNIT_USER:-${SUDO_USER:-${USER:-$(id -un)}}}}"
    if [[ -z "$RUN_USER_ARG" && -n "$UNIT_USER" ]]; then
        say "Run user: $UNIT_USER (kept from the installed unit; --run-user changes it)."
    fi
    if [[ -n "$RUN_USER_ARG" ]] && ! id -u "$RUN_USER" >/dev/null 2>&1; then
        say "Creating system user '$RUN_USER' for the service…"
        useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$RUN_USER"
    fi

    # The token lives in secrets/, which root owns (0750, group = the run user's group): the run
    # user can read its token but can never add, swap or symlink anything in there, so every
    # root write and chown below lands on the file it names. (Errata, OPS-47 Blocker: with
    # secrets/ owned by the run user, a planted `pane_token -> /etc/shadow` turned a rerun's
    # chown into /etc/shadow owned by the run user.)
    secure_token() {
        local dir="$INSTALL_DIR/secrets" tok="$INSTALL_DIR/secrets/pane_token" group tmp
        group="$(id -gn "$RUN_USER")"
        if [[ -L "$dir" || ( -e "$dir" && ! -d "$dir" ) ]]; then
            report "secrets/ isn't a plain directory" "check $dir" "a directory, or nothing yet" \
                "a symlink or a file" "move it aside (it isn't safe to use) and run this again. The token was not touched."
            exit 1
        fi
        mkdir -p "$dir"
        chown -h "root:$group" "$dir"
        chmod 0750 "$dir"
        # From here on, only root can change what is in secrets/.
        if [[ -n "$TOKEN" ]]; then
            tmp="$(mktemp "$dir/.pane_token.XXXXXX")"
            printf '%s' "$TOKEN" > "$tmp"
            chown -h "$RUN_USER:$group" "$tmp"
            chmod 0400 "$tmp"
            # A directory (or anything) planted at the name would swallow the token, so it goes
            # first, and mv -T never moves into a directory (Errata, OPS-47 Low).
            if [[ -L "$tok" || ( -e "$tok" && ! -f "$tok" ) ]]; then rm -rf -- "$tok"; fi
            mv -f -T "$tmp" "$tok"
            say "Saved the Pane token to $tok (0400, $RUN_USER)."
        elif [[ -L "$tok" || ( -e "$tok" && ( ! -f "$tok" || "$(stat -c %h "$tok")" != 1 ) ) ]]; then
            rm -rf -- "$tok"
            report "the saved Pane token wasn't a plain file (removed)" "check $tok" \
                "a regular file with one link" "a symlink, a hard link or not a file" \
                "run this again with the token add-box.sh printed on pane (--token-stdin)."
        elif [[ -f "$tok" ]]; then
            chown -h "$RUN_USER:$group" "$tok"   # the run user may have changed
            chmod 0400 "$tok"
        fi
    }

    # The inboxes (OPS-147, Errata General #6191): the root is the run user's, 0755, so no site can
    # swap its own folder for a link; each <site> folder is made without following links, owned by the
    # site's uid with the run user's group, 2770 (the site writes, telemetry reads and deletes).
    place_inboxes() {
        [[ -n "$INBOX" ]] || return 0
        local root="${TELEMETRY_INBOX_ROOT:-/var/lib/telemetry/inbox}" group e site uid p
        group="$(id -gn "$RUN_USER")"
        if [[ "$root" == /var/lib/telemetry/inbox ]]; then install -d -o root -g root -m 0755 /var/lib/telemetry; fi
        if [[ -L "$root" || ( -e "$root" && ! -d "$root" ) ]]; then
            report "the inbox folder isn't a plain directory" "check $root" "a directory, or nothing yet" \
                "a symlink or a file" "move it aside and run this again. No inbox was set up."
            exit 1
        fi
        install -d -o "$RUN_USER" -g "$group" -m 0755 "$root"
        chown -h "$RUN_USER:$group" "$root"; chmod 0755 "$root"
        IFS=',' read -r -a inbox_entries <<<"$INBOX"
        for e in "${inbox_entries[@]}"; do
            site="${e%%:*}"; uid="${e#*:}"; uid="${uid%%:*}"; p="$root/$site"
            if [[ -L "$p" || ( -e "$p" && ! -d "$p" ) ]]; then
                report "a site's inbox isn't a plain directory" "check $p" "a directory, or nothing yet" \
                    "a symlink or a file" "move it aside and run this again. The other inboxes were set up."
                continue
            fi
            [[ -d "$p" ]] || mkdir -m 0770 "$p"
            chown -h "$uid:$group" "$p"
            chmod 2770 "$p"
            say "Inbox for $site: $p ($uid, group $group, 2770). Bind-mount it read-write into $site's container."
        done
    }

    if [[ "${TELEMETRY_SKIP_SERVICE:-0}" == 1 ]]; then
        # Tests: .env and the token only; no venv, no systemd.
        chown -h "$RUN_USER" "$INSTALL_DIR/.env" 2>/dev/null || true
        secure_token
        place_inboxes
        place_updater_linux
        say "TELEMETRY_SKIP_SERVICE=1: .env, token and updater files only."
        exit 0
    fi

    # What a fresh Ubuntu box lacks (pane's first install, Nov 13): venv/ensurepip and pip.
    missing=()
    command -v python3 >/dev/null || missing+=(python3)
    # Ubuntu's python3 imports ensurepip even without python3-venv; only making a venv tells.
    venv_probe="$(mktemp -d)"
    python3 -m venv "$venv_probe/v" >/dev/null 2>&1 || missing+=(python3-venv)
    rm -rf "$venv_probe"
    python3 -m pip --version >/dev/null 2>&1 || missing+=(python3-pip)
    command -v git >/dev/null || missing+=(git)
    if [[ ${#missing[@]} -gt 0 ]]; then
        if [[ -n "$PROFILE" ]] && command -v apt-get >/dev/null; then
            say "Installing ${missing[*]}…"
            DEBIAN_FRONTEND=noninteractive apt-get update -q >/dev/null
            DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${missing[@]}" >/dev/null
        else
            report "missing packages" "checked for python3, venv, pip and git" "all present" "missing: ${missing[*]}" \
                "sudo apt install -y ${missing[*]}, then run ./install.sh again. .env is kept."
            exit 1
        fi
    fi

    say "Creating venv…"
    # A venv the service user already owns is rebuilt AS that user: running its pip as root would
    # run whatever that user put there as root (Errata, OPS-19 L5).
    AS=()
    if [[ -d "$INSTALL_DIR/venv" && "$(stat -c %U "$INSTALL_DIR/venv")" != root ]]; then
        AS=(runuser -u "$(stat -c %U "$INSTALL_DIR/venv")" --)
    fi
    "${AS[@]}" python3 -m venv "$INSTALL_DIR/venv"
    "${AS[@]}" "$INSTALL_DIR/venv/bin/pip" install --quiet --upgrade pip
    "${AS[@]}" "$INSTALL_DIR/venv/bin/pip" install --quiet "${PIP_REQ[@]}"
    chown -R "$RUN_USER" "$INSTALL_DIR/venv" 2>/dev/null || true
    # .env is written root-owned (umask 077 under the sudo re-exec), but the
    # service runs as $RUN_USER. Hand it over so config.py can read it; mode
    # stays 0600 so the MQTT password remains owner-only.
    chown -h "$RUN_USER" "$INSTALL_DIR/.env" 2>/dev/null || true

    secure_token
    place_inboxes

    say "Installing systemd unit + timer (run user: $RUN_USER)…"
    sed -e "s#__INSTALL_DIR__#$INSTALL_DIR#g" -e "s#__RUN_USER__#$RUN_USER#g" \
        "$INSTALL_DIR/service/telemetry.service" \
        > "$UNIT_DIR/${SERVICE_NAME}.service"
    cp "$INSTALL_DIR/service/telemetry.timer" \
        "$UNIT_DIR/${SERVICE_NAME}.timer"
    systemctl daemon-reload
    systemctl enable --now "${SERVICE_NAME}.timer"
    place_updater_linux
    say "Done. Timer active. Run now:  sudo systemctl start ${SERVICE_NAME}.service"
    say "Logs:  journalctl -u ${SERVICE_NAME}.service -f"
    # Only when there is no token at all: a kept token needs nothing (pane's rerun, Nov 13).
    [[ -n "$TOKEN" || -s "$INSTALL_DIR/secrets/pane_token" ]] || say "Pane: put this box's token in $INSTALL_DIR/secrets/pane_token (0400, owned by $RUN_USER) — see README."
    [[ "$INSTALL_DIR" == /opt/telemetry ]] || \
        say "      Install dir isn't /opt/telemetry: also set PANE_TOKEN_FILE=$INSTALL_DIR/secrets/pane_token in .env."
    exit 0
fi

# ===========================================================================
# WINDOWS — venv + NSSM
# ===========================================================================
if [[ "$OS" == windows ]]; then
    command -v nssm >/dev/null || die "nssm not found on PATH. Install NSSM, then re-run."
    win() { command -v cygpath >/dev/null && cygpath -w "$1" || echo "$1"; }

    # The service runs as SYSTEM, and a venv's python.exe runs the base Python it was made from
    # (pyvenv.cfg's home). So the base must be one only admins can change: an all-users install
    # under Program Files, never PATH's, which can be a per-user install in the profile, writable
    # by an unelevated program (found on Eighty-Eight, Nov 20). The newest one wins.
    PY="$(printf '%s\n' "/c/Program Files/Python3"*/python.exe | sort -V | while IFS= read -r c; do [[ -x "$c" ]] && printf '%s\n' "$c"; done | tail -n 1)"
    [[ -n "$PY" ]] || die "no Python installed for all users (C:\\Program Files\\Python3*). The service runs as SYSTEM, so it can't use a per-user Python. Install one: winget install -e --id Python.Python.3.14 --scope machine (or python.org's installer with \"Install for all users\"), then re-run."
    VENV_PY="$INSTALL_DIR/venv/Scripts/python.exe"
    venv_home="$(sed -n 's/^home *= *//p' "$INSTALL_DIR/venv/pyvenv.cfg" 2>/dev/null | tr -d '\r')"
    want_home="$(win "$(dirname "$PY")")"
    # Windows won't replace a python.exe or .pyd the running service has open, so the service
    # stops for the venv and pip; it starts again below.
    nssm stop "$SERVICE_NAME" >/dev/null 2>&1 || true
    if [[ ! -x "$VENV_PY" || "${venv_home,,}" != "${want_home,,}" ]]; then
        [[ -z "$venv_home" ]] || say "The venv was made from $venv_home; rebuilding it from $want_home."
        rm -rf "$INSTALL_DIR/venv"
        say "Creating venv from $(win "$PY")…"
        "$PY" -m venv "$INSTALL_DIR/venv" || die "could not create the venv with $(win "$PY")."
    fi
    "$VENV_PY" -m pip install --quiet --upgrade pip
    "$VENV_PY" -m pip install --quiet "${PIP_REQ[@]}" || die "pip install failed (the service is stopped; fix the cause and re-run)."
    mkdir -p "$INSTALL_DIR/logs"

    WDIR="$(win "$INSTALL_DIR")"
    WVENV_PY="$(win "$VENV_PY")"
    WOUT="$(win "$INSTALL_DIR/logs/telemetry.out.log")"
    WERR="$(win "$INSTALL_DIR/logs/telemetry.err.log")"

    say "Registering NSSM service '$SERVICE_NAME'…"
    nssm install "$SERVICE_NAME" "$WVENV_PY" "-m" "telemetry" 2>/dev/null || \
        nssm set "$SERVICE_NAME" Application "$WVENV_PY"
    nssm set "$SERVICE_NAME" AppDirectory "$WDIR"
    nssm set "$SERVICE_NAME" AppParameters "-m telemetry"
    nssm set "$SERVICE_NAME" AppStdout "$WOUT"
    nssm set "$SERVICE_NAME" AppStderr "$WERR"
    nssm set "$SERVICE_NAME" Start SERVICE_AUTO_START
    # Rotate the logs at 10 MB, also while running (OPS-76: Eighty-Eight's had reached 63 MB).
    # NSSM never deletes the old ones; the self-updater's hourly task keeps the newest five.
    nssm set "$SERVICE_NAME" AppRotateFiles 1
    nssm set "$SERVICE_NAME" AppRotateOnline 1
    nssm set "$SERVICE_NAME" AppRotateSeconds 0
    nssm set "$SERVICE_NAME" AppRotateBytes 10485760

    say "Starting service (runs as LocalSystem — the venv makes that sufficient)…"
    nssm start "$SERVICE_NAME" 2>/dev/null || nssm restart "$SERVICE_NAME"

    # SYSTEM runs this checkout (the service, and the hourly self-updater), so nobody but SYSTEM
    # and Administrators may change a byte of it: a folder made under C:\ inherits "Authenticated
    # Users: Modify", which would let any signed-in user edit update.sh or .git/config and run as
    # SYSTEM on the next hourly run (Errata, OPS-75 B1). Users keep read access. The owner moves to
    # Administrators too, since an owner can always rewrite the ACL. MSYS would turn icacls' and
    # schtasks' /switches into paths, hence MSYS_NO_PATHCONV.
    # No /C: icacls stops at the first file it can't change and exits non-zero, and the summary is
    # checked as well, so a partial lock is never taken for a whole one (Errata, OPS-75 L6).
    ICACLS_OUT=""
    icacls_all() {   # icacls arguments...; keeps icacls' own words for the error below
        ICACLS_OUT="$(MSYS_NO_PATHCONV=1 icacls "$@" 2>&1 | tr -d '\r')" && ! grep -qE 'Failed processing [1-9]' <<<"$ICACLS_OUT"
    }
    lock_dir() {   # dir, extra grants...
        local d="$1"; shift
        # 1. Administrators take ownership. A file owned by the user who cloned it would otherwise
        #    refuse the admin's permission change (Eighty-Eight, Nov 20: 1,138 of 1,315 files).
        #    takeown works whatever the DACL says, and an owner can always set the DACL.
        MSYS_NO_PATHCONV=1 takeown /F "$(win "$d")" /A /R /D Y >/dev/null 2>&1 \
            || die "could not make Administrators the owner of $(win "$d") (takeown failed)."
        # 2. The folder itself: no inheritance from above, only these grants, inherited downwards.
        #    Not /T: with /T, icacls strips the inherited ACEs from every file below and puts the
        #    grants on the folder alone, leaving the files with an empty DACL that even SYSTEM
        #    can't read (also Eighty-Eight, Nov 20).
        icacls_all "$(win "$d")" /inheritance:r /grant:r "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F" "$@" \
            || die "could not lock $(win "$d") to SYSTEM and Administrators; icacls said: $(grep -vE '^(processed file|Successfully processed)' <<<"$ICACLS_OUT" | head -n 3 | tr '\n' ' ')"
        # 3. Everything below goes back to inheriting from the folder, dropping any ACE of its own.
        if [[ -n "$(ls -A "$d")" ]]; then
            icacls_all "$(win "$d")\\*" /reset /T \
                || die "could not reset the permissions under $(win "$d") to inherit; icacls said: $(grep -vE '^(processed file|Successfully processed)' <<<"$ICACLS_OUT" | head -n 3 | tr '\n' ' ')"
        fi
    }
    lock_dir "$INSTALL_DIR" "*S-1-5-32-545:(OI)(CI)RX"
    say "Locked $(win "$INSTALL_DIR"): SYSTEM and Administrators change it, Users read it."

    # The trusted release keys and the self-updater (OPS-75), in secrets\ (SYSTEM and
    # Administrators only: ProgramData's default ACL lets any user create files beside it, and
    # whoever made the folder first would still own it).
    SECRETS=/c/ProgramData/telemetry/secrets
    mkdir -p "$SECRETS/bin" "$SECRETS/state" "$SECRETS/heartbeat"
    lock_dir "$SECRETS"

    # NSSM from a folder only admins can write (Errata, OPS-75 r2 B1). A per-user NSSM (scoop's,
    # say) sits in a folder Malorie's own account can write, so the service, and the SYSTEM task
    # that restarts it, would run whatever an unelevated program put there. Copy the binary the
    # service already uses (its ImagePath) into secrets\bin and point the service at the copy;
    # update.sh uses that copy when it's there.
    NSSM_PIN="$SECRETS/bin/nssm.exe"
    nssm_now="$(MSYS_NO_PATHCONV=1 reg query "HKLM\\SYSTEM\\CurrentControlSet\\Services\\$SERVICE_NAME" /v ImagePath 2>/dev/null \
        | tr -d '\r' | sed -n 's/^[[:space:]]*ImagePath[[:space:]]*REG_[A-Z_]*[[:space:]]*//p' | sed 's/^"//; s/"$//')"
    [[ -n "$nssm_now" ]] || die "could not read the $SERVICE_NAME service's ImagePath (reg query failed)."
    nssm_now="$(cygpath -u "$nssm_now")"
    if [[ "${nssm_now,,}" != "${NSSM_PIN,,}" ]]; then
        [[ -f "$nssm_now" ]] || die "the $SERVICE_NAME service runs $(win "$nssm_now"), which isn't there."
        cp -f "$nssm_now" "$NSSM_PIN" || die "could not copy NSSM into $(win "$SECRETS/bin")."
        lock_dir "$SECRETS"
        MSYS_NO_PATHCONV=1 sc.exe config "$SERVICE_NAME" binPath= "$(win "$NSSM_PIN")" >/dev/null \
            || die "could not point the $SERVICE_NAME service at $(win "$NSSM_PIN") (sc config failed)."
        say "NSSM: the service now runs $(win "$NSSM_PIN") (was $(win "$nssm_now")); it takes effect at the next restart."
    fi

    if [[ -f "$INSTALL_DIR/allowed_signers" ]] && grep -qE '^[^#[:space:]]' "$INSTALL_DIR/allowed_signers"; then
        cp -f "$INSTALL_DIR/allowed_signers" "$SECRETS/allowed_signers"
        say "Trusted release keys: $(grep -cE '^[^#[:space:]]' "$SECRETS/allowed_signers") in $(win "$SECRETS/allowed_signers")."
    fi
    if [[ -f "$INSTALL_DIR/autoupdate.sh" ]]; then
        cp -f "$INSTALL_DIR/autoupdate.sh" "$SECRETS/bin/autoupdate.sh"
        # The task runs a short wrapper (schtasks /TR is capped near 260 characters): it names the
        # install dir, keeps the newest five rotated NSSM logs, and appends to a log of its own.
        cat > "$SECRETS/bin/run-autoupdate.sh" <<WRAP
#!/bin/bash
# Written by install.sh (OPS-75): the SYSTEM task "system-telemetry-autoupdate" runs this hourly.
log=$SECRETS/state/autoupdate.log
[ "\$(stat -c %s "\$log" 2>/dev/null || echo 0)" -gt 1048576 ] && mv -f "\$log" "\$log.1"
for kind in out err; do
    ls -1t "$INSTALL_DIR/logs/telemetry.\$kind-"*.log 2>/dev/null | tail -n +6 | while IFS= read -r f; do rm -f -- "\$f"; done
done
export TELEMETRY_DIR="$INSTALL_DIR"
exec bash "$SECRETS/bin/autoupdate.sh" >>"\$log" 2>&1
WRAP
        lock_dir "$SECRETS"   # the new files inherit, but say so explicitly
        BASH_W="$(win "$(command -v bash)")"
        MSYS_NO_PATHCONV=1 schtasks /Create /F /TN "system-telemetry-autoupdate" /RU SYSTEM /RL HIGHEST /SC HOURLY \
            /TR "\"$BASH_W\" -l $SECRETS/bin/run-autoupdate.sh" >/dev/null \
            || die "could not create the scheduled task system-telemetry-autoupdate (schtasks failed)."
        say "Self-updater: $(win "$SECRETS/bin/autoupdate.sh"), hourly as SYSTEM; ring ${RING:-main}."
    fi

    say "Done."
    cat <<EOF
Logs:               $INSTALL_DIR/logs/telemetry.{out,err}.log
Reconfigure later:  ./install.sh --reconfigure
Pane token (if PANE_URL is set): C:\ProgramData\telemetry\secrets\pane_token, see README
EOF
    exit 0
fi
