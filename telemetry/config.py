"""Configuration: environment variables, optional .env file, shared helpers.

The same .env schema is used on Linux and Windows (msys/mingw bash). The service
manager (systemd EnvironmentFile / NSSM AppEnvironmentExtra) injects these into
the process environment; for manual runs we also parse a .env sitting next to the
installed package so `python -m telemetry` behaves identically from a shell.
"""

import os
import re
import socket
import sys


# ---------------------------------------------------------------------------
# .env loader (no external dependency). Service-provided env always wins.
# ---------------------------------------------------------------------------
def _load_dotenv():
    """Parse a .env next to the package root (one dir up) if present.

    Only sets keys not already in os.environ, so values injected by systemd/NSSM
    take precedence over the file. Silent if the file is missing or malformed.
    """
    here = os.path.dirname(os.path.abspath(__file__))
    env_path = os.path.join(os.path.dirname(here), ".env")
    try:
        with open(env_path, "r", encoding="utf-8") as f:
            for raw in f:
                line = raw.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                key, _, val = line.partition("=")
                key = key.strip()
                val = val.strip().strip('"').strip("'")
                if key and key not in os.environ:
                    os.environ[key] = val
    except FileNotFoundError:
        pass
    except Exception as e:  # never let config parsing crash the service
        print(f"[config] .env parse warning: {e}", file=sys.stderr, flush=True)


_load_dotenv()


def _flag(name, default="0"):
    return os.environ.get(name, default) not in ("0", "", "false", "False")


# ---------------------------------------------------------------------------
# MQTT
# ---------------------------------------------------------------------------
# MQTT_HOST set but empty = MQTT off (a box that only reports to Pane). Unset keeps
# the old default.
MQTT_HOST = os.environ.get("MQTT_HOST", "homehub.local").strip()
MQTT_PORT = int(os.environ.get("MQTT_PORT", "1883"))
MQTT_USER = os.environ.get("MQTT_USER", "")
MQTT_PASS = os.environ.get("MQTT_PASS", "")
DISCOVERY_PREFIX = os.environ.get("MQTT_DISCOVERY_PREFIX", "homeassistant")

# ---------------------------------------------------------------------------
# Pane (VictoriaMetrics backplane on the tailnet) - second output, Influx line
# protocol over HTTP. PANE_URL empty = off. The bearer token is NEVER an env var:
# it is read from PANE_TOKEN_FILE each cycle (see pane.py).
# ---------------------------------------------------------------------------
PANE_URL = os.environ.get("PANE_URL", "").strip().rstrip("/")
PANE_TOKEN_FILE = (os.environ.get("PANE_TOKEN_FILE", "").strip()
                   or (r"C:\ProgramData\telemetry\secrets\pane_token" if os.name == "nt"
                       else "/opt/telemetry/secrets/pane_token"))


def _positive_float(name, default):
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        value = float(raw)
        if value > 0 and value != float("inf"):
            return value
    except ValueError:
        pass
    print(f"[config] {name}={raw!r} is not a positive number; using {default:g}",
          file=sys.stderr, flush=True)
    return default


PANE_TIMEOUT = _positive_float("PANE_TIMEOUT", 10.0)   # seconds, per socket operation
SITES_TIMEOUT = _positive_float("SITES_TIMEOUT", 8.0)  # seconds, per socket operation, per site
SITES_DEADLINE = _positive_float("SITES_DEADLINE", 15.0)  # seconds for the whole round of probes

# ---------------------------------------------------------------------------
# Identity
# ---------------------------------------------------------------------------
# Friendly host name used in entity names/ids. Defaults to the actual hostname.
# An empty TELEMETRY_HOST_NAME= (install.sh writes one when the name is left blank) means the
# OS hostname, the same as unset.
HOST = ((os.environ.get("TELEMETRY_HOST_NAME") or "").strip()
        or (os.environ.get("GPU_HOST_NAME") or "").strip()
        or socket.gethostname()).lower()

# ---------------------------------------------------------------------------
# Roles — explicit per machine (replaces inferring LHM from LHM_URL presence)
# ---------------------------------------------------------------------------
# GPUs (nvidia-smi): reported whenever nvidia-smi is installed, with no setting needed. "off" turns
# them off; "1"/"on" also complains when nvidia-smi is missing. Anything else, including the "0" that
# older installs wrote for the host profile, is "auto": a box that has NVIDIA cards reports them.
NVIDIA_MODE = (os.environ.get("TELEMETRY_NVIDIA", "auto").strip().lower() or "auto")
_NV_RAW = NVIDIA_MODE
NVIDIA_MODE = {"off": "off", "never": "off", "1": "on", "on": "on", "true": "on"}.get(NVIDIA_MODE, "auto")
# One exception to "0 means auto": with LHM_GPUS=1 the box takes its GPUs from LHM, and an explicit 0
# was how such a box said "not nvidia-smi too". Keep that, or each card would be counted twice.
if _NV_RAW == "0" and os.environ.get("LHM_GPUS", "0").strip().lower() in ("1", "true", "yes", "on"):
    NVIDIA_MODE = "off"
TELEMETRY_NVIDIA = NVIDIA_MODE != "off"             # run the nvidia-smi collector (auto or on)
TELEMETRY_LHM = _flag("TELEMETRY_LHM", "0")         # run LibreHardwareMonitor reader (Windows)
LHM_GPUS = _flag("LHM_GPUS", "0")                   # include GPUs from LHM (Arc boxes)
TELEMETRY_HOST = _flag("TELEMETRY_HOST", "0")       # run psutil host collector (Linux)
TELEMETRY_SITES = _flag("TELEMETRY_SITES", "0")     # probe the public sites' health (pane only)
TELEMETRY_POSTGRES = _flag("TELEMETRY_POSTGRES", "0")  # read this box's Postgres (dbserver, dbserver-2)

# Disk failed-command counts (OPS-127, OPS-152): auto skips virtual disks (a Linode's QEMU disk, WSL's
# Hyper-V ones), whose counts smartd's polling raises with nothing wrong; all keeps them; none sends none.
# The box finds out for itself, so this is only for an odd one. Anything else reads as auto.
_blockdev = os.environ.get("TELEMETRY_BLOCKDEV", "").strip().lower()
BLOCKDEV = _blockdev if _blockdev in ("auto", "all", "none") else "auto"
BLOCKDEV_SET_BADLY = bool(_blockdev) and BLOCKDEV != _blockdev

# ---------------------------------------------------------------------------
# Postgres (TELEMETRY_POSTGRES=1, Linux): telemetry/postgres.py. Read-only, as PG_ROLE over the local
# socket by peer auth (README, "Postgres"). PG_CLUSTER names the series on Pane (default: hostname).
# ---------------------------------------------------------------------------
PG_CLUSTER = os.environ.get("TELEMETRY_PG_CLUSTER", "").strip()
PG_ROLE = os.environ.get("TELEMETRY_PG_ROLE", "telemetry").strip() or "telemetry"
PG_SOCKET_DIR = os.environ.get("TELEMETRY_PG_SOCKET_DIR", "/var/run/postgresql").strip() or "/var/run/postgresql"
# Where to measure the disk when Postgres can't be asked for its data directory (it's down).
PG_DATA_DIR_FALLBACK = os.environ.get("TELEMETRY_PG_DATA_DIR", "/var/lib/postgresql").strip() or "/var/lib/postgresql"

# ---------------------------------------------------------------------------
# Site probes (TELEMETRY_SITES=1, pane only): GET each https URL in sites.txt every cycle and report
# whether it answered, its status code, latency, the health JSON's status/db, and days until its TLS
# certificate expires. The list and the control URL are fixed here, not read from .env: they change
# by PR and arrive with the next release. SITES_CONTROL_URL is probed too: if it fails as well, the
# problem is this box's internet, not the sites (alert rules use it to stay quiet).
# ---------------------------------------------------------------------------
SITES_FILE = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "sites.txt")
SITES_CONTROL_URL = "https://www.google.com/generate_204"

# Folder of status files that occasional jobs write (heartbeats.py); empty = off. Chonky's 04:00
# backup pull writes C:\scripts\status\*.json.
HEARTBEATS_DIR = os.environ.get("HEARTBEATS_DIR", "").strip()

# Site inboxes (OPS-147): apps on this box hand heartbeats and security events to telemetry through a
# folder each, and telemetry sends them with this box's token, so sites hold no Pane token. telemetry/inbox.py.
#   TELEMETRY_INBOX=amazonapi:10001:failed_signin+code_reuse,mindboard:10003
# is site:uid[:kind+kind...], comma-separated; install.sh --inbox writes it and makes the folders. Without
# kinds, any kind matching the name rule is taken. Linux only for now.
INBOX_ROOT = (os.environ.get("TELEMETRY_INBOX_ROOT", "").strip() or "/var/lib/telemetry/inbox")
_INBOX_SITE = re.compile(r"[a-z0-9][a-z0-9-]{0,39}")
_INBOX_KIND = re.compile(r"[a-z0-9_]{1,40}")


def _inbox(raw):
    """{site: {"uid": int, "kinds": frozenset or None}} from TELEMETRY_INBOX; bad entries are skipped."""
    out = {}
    for entry in (raw or "").split(","):
        entry = entry.strip()
        if not entry:
            continue
        parts = entry.split(":")
        if len(parts) not in (2, 3) or not _INBOX_SITE.fullmatch(parts[0]) or not parts[1].isdigit():
            continue
        kinds = None
        if len(parts) == 3 and parts[2]:
            ks = parts[2].split("+")
            if not all(_INBOX_KIND.fullmatch(k) for k in ks):
                continue
            kinds = frozenset(ks)
        out.setdefault(parts[0], {"uid": int(parts[1]), "kinds": kinds})
    return out


INBOX = _inbox(os.environ.get("TELEMETRY_INBOX", ""))

# The self-updater's own heartbeat (OPS-75): autoupdate.sh, outside the checkout and run as root or
# SYSTEM, writes telemetry-update.json here after each run. Read on every box when the folder
# exists; root's or Administrators' only to write.
UPDATER_HEARTBEAT_DIR = (os.environ.get("TELEMETRY_UPDATER_HEARTBEAT_DIR", "").strip()
                         or (r"C:\ProgramData\telemetry\secrets\heartbeat" if sys.platform == "win32"
                             else "/var/lib/telemetry/heartbeat"))

# The release this checkout runs: update.sh's finish writes the tag to VERSION (OPS-75). The
# self-updater's health check looks for it in the run's output.
INSTALL_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def _version():
    try:
        with open(os.path.join(INSTALL_DIR, "VERSION"), encoding="ascii") as f:
            v = f.read(32).strip()
    except (OSError, UnicodeDecodeError):
        return "unknown"
    return v if re.fullmatch(r"v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", v) else "unknown"


VERSION = _version()


def version_num(v):
    """vMAJOR.MINOR.PATCH as one number Pane can compare (v1.10.1 -> 11001); 0 for unknown."""
    m = re.fullmatch(r"v(\d+)\.(\d+)\.(\d+)", v or "")
    return int(m.group(1)) * 10000 + int(m.group(2)) * 100 + int(m.group(3)) if m else 0


VERSION_NUM = version_num(VERSION)

# How this box takes new releases (OPS-144, for Pane's Telemetry page): autoupdate.sh reads the same
# setting from .env, with main as its default. Windows has no self-updater, so it updates by hand: off.
_ring = (os.environ.get("TELEMETRY_UPDATE_RING") or "").strip()
UPDATE_RING = _ring if _ring in ("canary", "main", "off") else ("main" if sys.platform.startswith("linux") else "off")

# Platform flag: the Linux host collector (psutil/lm-sensors) only runs here.
IS_LINUX = sys.platform.startswith("linux")

# ---------------------------------------------------------------------------
# Loaded-model labels: found on their own (nvidia.read_models). Every process on a card is looked
# up: llama-server by its --alias/-m, Ollama through its local API, anything else by name. Nothing
# to configure. "off" turns labels off; "lmstudio" keeps the LM Studio API adapter. Older installs'
# none / llamaserver / docker / ollama all mean auto now: auto covers each of them per card.
# ---------------------------------------------------------------------------
MODEL_SOURCE = (os.environ.get("MODEL_SOURCE", "auto").strip().lower() or "auto")
if MODEL_SOURCE not in ("off", "lmstudio"):
    _OLLAMA_SET = MODEL_SOURCE == "ollama"
    MODEL_SOURCE = "auto"
else:
    _OLLAMA_SET = False
MODEL_API_URL = os.environ.get("MODEL_API_URL", "http://127.0.0.1:11434")
# Ollama's local API (auto mode): MODEL_API_URL only when the box was set up for Ollama; otherwise
# Ollama's own default. Other values of MODEL_API_URL were llama-server URLs, no longer needed.
OLLAMA_URL = (MODEL_API_URL.split(",")[0].strip().rstrip("/") if _OLLAMA_SET and MODEL_API_URL.strip()
              else "http://127.0.0.1:11434")
MODEL_API_PATH = os.environ.get("MODEL_API_PATH", "/api/v0/models")
# Locality filter: comma-separated, case-insensitive substrings. When set, only
# loaded models whose id contains one of these are reported (LM Studio's `lms
# link` surfaces models from other linked boxes with no host field). Empty = all.
MODEL_FILTER = [s.strip().lower() for s in
                os.environ.get("MODEL_FILTER", "").split(",") if s.strip()]

# ---------------------------------------------------------------------------
# LibreHardwareMonitor
# ---------------------------------------------------------------------------
# Web-server JSON endpoint, e.g. http://localhost:8085/data.json
LHM_URL = os.environ.get("LHM_URL", "http://localhost:8085/data.json").strip()
# Optional include-filter for LHM GPU names (e.g. "Arc" to pick only the B580).
LHM_GPU_INCLUDE = os.environ.get("LHM_GPU_INCLUDE", "").strip()

# ---------------------------------------------------------------------------
# Runtime
# ---------------------------------------------------------------------------
# LOOP_INTERVAL set (seconds) -> run forever (NSSM/Windows). Unset -> single shot
# (systemd timer on Linux).
LOOP_INTERVAL = os.environ.get("LOOP_INTERVAL", "").strip()
DEBUG = _flag("DEBUG", "0")


# ---------------------------------------------------------------------------
# Shared helpers
# ---------------------------------------------------------------------------
def slug(s):
    return "".join(c if c.isalnum() else "_" for c in str(s).lower()).strip("_")


def dbg(*a):
    if DEBUG:
        print("[debug]", *a, file=sys.stderr, flush=True)


def _one_line(value):
    """Collapse a value to a single line so each report field stays on its own row."""
    return " ".join(str(value).split())


def report(title, did, expected, got, nxt):
    """Print an error (or warning) to stderr in the house format:

        !!! <title>
            Did:      <what it tried>
            Expected: <what should have happened>
            Got:      <what happened instead>
            Next:     <what to check>

    Callers must never pass a secret into any field.
    """
    print(f"!!! {_one_line(title)}\n"
          f"    Did:      {_one_line(did)}\n"
          f"    Expected: {_one_line(expected)}\n"
          f"    Got:      {_one_line(got)}\n"
          f"    Next:     {_one_line(nxt)}",
          file=sys.stderr, flush=True)
