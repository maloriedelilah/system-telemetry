"""Which release this box runs, as Pane sees it (OPS-144): version_num, the update ring, the line.

Standalone script; the exit status is the verdict (CI runs every tests/test_*.py).
Run from the repo root:  python tests/test_version.py
"""
import importlib, os, subprocess, sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
sys.path.insert(0, ROOT)
from telemetry import config, pane  # noqa: E402

FAILS, COUNT = [], [0]


def check(name, cond, got=None):
    COUNT[0] += 1
    if cond:
        print("ok  " + name)
    else:
        FAILS.append(name)
        print("FAIL " + name + ("" if got is None else "\n     got: %r" % (got,)))


for v, n in (("v1.10.1", 11001), ("v1.9.6", 10906), ("v2.0.0", 20000), ("v0.0.1", 1),
             ("unknown", 0), ("", 0), (None, 0), ("1.10.1", 0), ("v1.10", 0), ("v1.10.1-rc1", 0)):
    check("version_num(%r) = %d" % (v, n), config.version_num(v) == n, config.version_num(v))
check("releases compare in order", config.version_num("v1.10.0") > config.version_num("v1.9.6")
      > config.version_num("v1.9.5"))

check("the line", pane.version_lines("v1.10.1", "canary", 11001) == ["telemetry_version,version=v1.10.1,ring=canary num=11001"],
      pane.version_lines("v1.10.1", "canary", 11001))
check("unknown is still sent, at 0", pane.version_lines("unknown", "off", 0) == ["telemetry_version,version=unknown,ring=off num=0"])
check("no version or ring falls back", pane.version_lines(None, None, None) == ["telemetry_version,version=unknown,ring=main num=0"])


def ring_with(value, platform=None):
    """config.UPDATE_RING as a fresh process sees it with TELEMETRY_UPDATE_RING=value."""
    env = dict(os.environ)
    env.pop("TELEMETRY_UPDATE_RING", None)
    if value is not None:
        env["TELEMETRY_UPDATE_RING"] = value
    code = "import sys; sys.platform = %r if %r else sys.platform\nfrom telemetry import config; print(config.UPDATE_RING)" % (
        platform or "", bool(platform))
    return subprocess.run([sys.executable, "-c", code], cwd=ROOT, env=env, capture_output=True, text=True).stdout.strip()


check("ring from the setting", ring_with("canary") == "canary", ring_with("canary"))
check("off is kept", ring_with("off") == "off")
check("an unknown ring falls back to the default", ring_with("weekly") in ("main", "off"), ring_with("weekly"))
check("no setting on Linux reads main (autoupdate's default)", ring_with(None, "linux") == "main", ring_with(None, "linux"))
check("no setting on Windows reads off (no self-updater there)", ring_with(None, "win32") == "off", ring_with(None, "win32"))

print("\n%d checks, %d failed" % (COUNT[0], len(FAILS)))
sys.exit(1 if FAILS else 0)
