"""A smoke test for Windows boxes (Chonky, Eighty-Eight), run in CI's windows job (OPS-161).

v1.12.2 imported a Unix-only module at the top of telemetry/inbox.py and crashed on every Windows box; the
Linux tests couldn't see it. This runs the parts of a cycle that don't need a GPU, Pane or MQTT, on a
real Windows Python: the package imports, the declared kinds build, and the inbox reader stands aside.

    python -B tests/test_windows_smoke.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

from telemetry import __main__ as main  # noqa: E402
from telemetry import config, inbox, pane  # noqa: E402

FAILS = []


def check(name, cond, got=None):
    print(("ok   " if cond else "FAIL ") + name + ("" if cond or got is None else "\n     got: %r" % (got,)))
    if not cond:
        FAILS.append(name)


check("this is the platform the job claims", sys.platform.startswith("win") == (os.name == "nt"), sys.platform)
if os.name == "nt":
    check("config knows it isn't Linux", not config.IS_LINUX)
    check("the Unix-only modules are absent here, and inbox imported anyway", inbox.pwd is None and inbox.grp is None)
    r = inbox.read()
    check("the inbox reader stands aside on Windows (no box reading, nothing taken)",
          r.get("box") is None and not r.get("taken") and not r.get("events"), r)
    check("the owner check answers without the Unix modules", inbox._in_our_group(1000) is False)
kinds = main.sending_kinds(main.heartbeat_folders())
check("the declared kinds build", isinstance(kinds, list) and "inbox" not in kinds, kinds)
check("no inbox lines from an empty reading", pane.inbox_lines(None) == [] and pane.inbox_lines({}) == [])

print("\n%d failed" % len(FAILS))
sys.exit(1 if FAILS else 0)
