"""Site inboxes (OPS-147): what telemetry takes from INBOX_ROOT/<site>/, what it refuses, and the
Pane lines. Uses a temporary root; the owner checks that need root run only when the test is root.

Standalone script; the exit status is the verdict (CI runs every tests/test_*.py).
Run from the repo root:  python tests/test_inbox.py
"""
import importlib, os, sys, tempfile, time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from telemetry import config, inbox, pane  # noqa: E402

main = importlib.import_module("telemetry.__main__")
FAILS, COUNT = [], [0]
NOW = 1_800_000_000


def check(name, cond, got=None):
    COUNT[0] += 1
    if cond:
        print("ok  " + name)
    else:
        FAILS.append(name)
        print("FAIL " + name + ("" if got is None else "\n     got: %r" % (got,)))


def fresh():
    root = tempfile.mkdtemp(prefix="inbox-test-")
    os.chmod(root, 0o755)
    for s in ("amazonapi", "mindboard"):
        os.mkdir(os.path.join(root, s))
        os.chmod(os.path.join(root, s), 0o2770)
    return root


def put(root, site, name, text, mode=0o640):
    p = os.path.join(root, site, name)
    with open(p, "w") as f:
        f.write(text)
    os.chmod(p, mode)
    return p


SITES = {"amazonapi": {"uid": os.getuid(), "kinds": frozenset({"failed_signin", "code_reuse"})},
         "mindboard": {"uid": os.getuid(), "kinds": None}}

# --- events ---------------------------------------------------------------------------------------
root = fresh()
put(root, "amazonapi", "failed_signin.aaaaaaaa.evt", "3\n")
put(root, "amazonapi", "failed_signin.bbbbbbbb.evt", "2")
put(root, "amazonapi", "code_reuse.cccccccc.evt", "1")
put(root, "amazonapi", ".failed_signin.dddddddd.evt.tmp", "9")          # a writer's temp file
put(root, "amazonapi", "made_up.eeeeeeee.evt", "1")                     # not one of amazonapi's kinds
put(root, "amazonapi", "failed_signin.ffffffff.evt", "0")               # a count of 0
put(root, "amazonapi", "failed_signin.gggggggg.evt", "2000000")         # over the cap
put(root, "amazonapi", "failed_signin.hhhhhhhh.evt", "lots")            # not a number
put(root, "amazonapi", "failed_signin.iiiiiiii.evt", "1" * 40)          # oversize
put(root, "amazonapi", "notes.txt", "hello")                            # not an inbox name
put(root, "mindboard", "pending_cap.jjjjjjjj.evt", "4")
os.symlink(os.path.join(root, "amazonapi", "code_reuse.cccccccc.evt"), os.path.join(root, "amazonapi", "code_reuse.kkkkkkkk.evt"))
os.link(os.path.join(root, "mindboard", "pending_cap.jjjjjjjj.evt"), os.path.join(root, "mindboard", "pending_cap.llllllll.evt"))
r = inbox.read(SITES, root, NOW)
check("events summed per site and kind", r["events"] == [("amazonapi", "code_reuse", 1), ("amazonapi", "failed_signin", 5)], r["events"])
check("a hard-linked file is refused, so its twin isn't counted twice (mindboard sends nothing)",
      not any(s == "mindboard" for s, _, _ in r["events"]), r["events"])
check("refused: made-up kind, count 0, over the cap, not a number, oversize, a stray name, a link",
      r["stats"]["amazonapi"] == {"waiting": 0, "refused": 7, "folder_ok": 1}, r["stats"]["amazonapi"])
check("refused: both hard-linked names", r["stats"]["mindboard"] == {"waiting": 0, "refused": 2, "folder_ok": 1}, r["stats"]["mindboard"])
check("the temp file is skipped, not refused", ".failed_signin.dddddddd.evt.tmp" not in [n for _, n, _ in r["taken"]])
check("three files taken", sorted(n for _, n, _ in r["taken"]) == ["code_reuse.cccccccc.evt", "failed_signin.aaaaaaaa.evt",
                                                                   "failed_signin.bbbbbbbb.evt"], r["taken"])

lines = pane.inbox_lines(r)
check("security_event lines labelled by the folder",
      "security_event,site=amazonapi,kind=failed_signin count=5" in lines and
      "security_event,site=amazonapi,kind=code_reuse count=1" in lines, lines)
check("an inbox line per site", "inbox,site=amazonapi waiting=0,refused=7,folder_ok=1" in lines and
      "inbox,site=mindboard waiting=0,refused=2,folder_ok=1" in lines, lines)

# commit: deletes what was taken, only if it's still the same file
os.replace(os.path.join(root, "amazonapi", "failed_signin.bbbbbbbb.evt"), os.path.join(root, "amazonapi", "x"))
put(root, "amazonapi", "failed_signin.bbbbbbbb.evt", "7")                # a new file under the same name
gone = inbox.commit(r["taken"], root)
left = sorted(os.listdir(os.path.join(root, "amazonapi")))
check("commit deletes the files Pane took", gone == 2 and "failed_signin.aaaaaaaa.evt" not in left
      and "code_reuse.cccccccc.evt" not in left, (gone, left))
check("a file replaced under the same name since the read is left", "failed_signin.bbbbbbbb.evt" in left, left)
check("refused files are never deleted", "made_up.eeeeeeee.evt" in left and "notes.txt" in left, left)
r2 = inbox.read(SITES, root, NOW)
check("the replacement is counted next cycle", ("amazonapi", "failed_signin", 7) in r2["events"], r2["events"])

# a flood: past the cap, files wait
root = fresh()
for i in range(inbox.MAX_EVENT_FILES + 7):
    put(root, "mindboard", "pending_cap.%08d.evt" % i, "1")
r = inbox.read(SITES, root, NOW)
check("at most MAX_EVENT_FILES taken a cycle", r["events"] == [("mindboard", "pending_cap", inbox.MAX_EVENT_FILES)], r["events"])
check("the rest wait (counted, not deleted)", r["stats"]["mindboard"]["waiting"] == 7, r["stats"]["mindboard"])
inbox.commit(r["taken"], root)
check("the waiting files are still there after commit", len(os.listdir(os.path.join(root, "mindboard"))) == 7)

# --- heartbeats -----------------------------------------------------------------------------------
root = fresh()
hb = '{"version": 1, "checks": [{"check": "%s", "last_ok": %d, "period_s": 30, "ok": %s}]}'
put(root, "amazonapi", "heartbeat-bridge.json", hb % ("amazonapi-bridge", NOW - 10, "true"))
put(root, "amazonapi", "heartbeat-stale.json", hb % ("amazonapi-stale", NOW - 100, "true"))
put(root, "amazonapi", "heartbeat-liar.json", hb % ("mindboard-liar", NOW, "true"))     # names another site
put(root, "amazonapi", "heartbeat-two.json", '{"version": 1, "checks": [{"check": "amazonapi-two", "last_ok": %d, "period_s": 30},'
    ' {"check": "amazonapi-two", "last_ok": %d, "period_s": 30}]}' % (NOW, NOW))
put(root, "amazonapi", "heartbeat-future.json", hb % ("amazonapi-future", NOW + 3600, "true"))
put(root, "amazonapi", "heartbeat-down.json", hb % ("amazonapi-down", NOW - 5, "false"))
r = inbox.read(SITES, root, NOW)
b = {x["check"]: x for x in r["beats"]}
check("a fresh beat is on time, its age from last_ok", b.get("amazonapi-bridge") == {"check": "amazonapi-bridge", "age_s": 10,
      "period_s": 30, "ok": 1, "site": "amazonapi"}, b.get("amazonapi-bridge"))
check("a stopped site's beat ages (the file's time, not when it was read)", b.get("amazonapi-stale", {}).get("age_s") == 100
      and b["amazonapi-stale"]["ok"] == 0, b.get("amazonapi-stale"))
check("ok=false is passed on", b.get("amazonapi-down", {}).get("ok") == 0, b.get("amazonapi-down"))
check("refused: a check not named for its file and folder, two checks, a time in the future",
      set(b) == {"amazonapi-bridge", "amazonapi-stale", "amazonapi-down"} and r["stats"]["amazonapi"]["refused"] == 3, (set(b), r["stats"]))
check("heartbeat lines", "heartbeat,check=amazonapi-bridge ok=1,age_s=10,period_s=30" in pane.inbox_lines(r), pane.inbox_lines(r))
check("heartbeat files are never taken for deletion", r["taken"] == [])

# --- the folders themselves ----------------------------------------------------------------------
root = fresh()
os.chmod(root, 0o775)
check("a root writable by group is refused outright", inbox.read(SITES, root, NOW)["stats"] == {})
os.chmod(root, 0o755)
real = tempfile.mkdtemp(prefix="inbox-elsewhere-")
put(real and os.path.dirname(real), os.path.basename(real), "pending_cap.mmmmmmmm.evt", "1")
os.rmdir(os.path.join(root, "mindboard"))
os.symlink(real, os.path.join(root, "mindboard"))
r = inbox.read(SITES, root, NOW)
check("a site folder that is a link isn't followed", not any(s == "mindboard" for s, _, _ in r["events"]), r["events"])
check("no sites, nothing read", inbox.read({}, root, NOW) == {"beats": [], "events": [], "stats": {}, "taken": []})

if os.getuid() == 0:
    root = fresh()
    os.chown(os.path.join(root, "amazonapi"), 4242, -1)
    put(root, "amazonapi", "failed_signin.nnnnnnnn.evt", "1")              # root-owned: not the folder's owner
    p = put(root, "amazonapi", "failed_signin.oooooooo.evt", "1")
    os.chown(p, 4242, -1)
    r = inbox.read(dict(SITES, amazonapi={"uid": 4242, "kinds": None}), root, NOW)
    check("only files owned by the folder's owner count", r["events"] == [("amazonapi", "failed_signin", 1)]
          and r["stats"]["amazonapi"]["refused"] == 1, (r["events"], r["stats"]))

# --- unknown is always taken (Errata): pane_inbox maps an off-list kind to it -------------------------
root = fresh()
put(root, "amazonapi", "unknown.pppppppp.evt", "2")
r = inbox.read(SITES, root, NOW)
check("kind=unknown is taken even with a kinds list", r["events"] == [("amazonapi", "unknown", 2)]
      and r["stats"]["amazonapi"]["refused"] == 0, (r["events"], r["stats"]))

# --- the folder must still be what install.sh made (Errata) ----------------------------------------
root = fresh()
put(root, "amazonapi", "failed_signin.qqqqqqqq.evt", "1")
os.chmod(os.path.join(root, "amazonapi"), 0o2775)
r = inbox.read(SITES, root, NOW)
check("a folder whose mode drifted from 2770 is refused whole", r["events"] == [] and r["taken"] == []
      and r["stats"]["amazonapi"]["folder_ok"] == 0, r)
check("and Pane hears folder_ok=0", "inbox,site=amazonapi waiting=0,refused=0,folder_ok=0" in pane.inbox_lines(r), pane.inbox_lines(r))
os.chmod(os.path.join(root, "amazonapi"), 0o2770)
other = dict(SITES, amazonapi={"uid": os.getuid() + 4242, "kinds": None})
r = inbox.read(other, root, NOW)
check("a folder owned by another uid than the configured one is refused", r["events"] == [] and r["stats"]["amazonapi"]["folder_ok"] == 0, r)
check("the same folder, configured right, is read", inbox.read(SITES, root, NOW)["events"] == [("amazonapi", "failed_signin", 1)])
if os.getuid() == 0:
    os.chown(os.path.join(root, "amazonapi"), -1, 4242)
    check("a folder in another group is refused", inbox.read(SITES, root, NOW)["stats"]["amazonapi"]["folder_ok"] == 0)
    os.chown(os.path.join(root, "amazonapi"), -1, os.getegid())
    os.chown(root, 4242, -1)
    check("a root owned by someone other than root or telemetry is refused outright", inbox.read(SITES, root, NOW)["stats"] == {})

# --- settings and the declared kind ----------------------------------------------------------------
check("TELEMETRY_INBOX parsing", config._inbox("amazonapi:10001:failed_signin+code_reuse, mindboard:10003 ,Bad:1,x:y,a:1:BAD")
      == {"amazonapi": {"uid": 10001, "kinds": frozenset({"failed_signin", "code_reuse"})},
          "mindboard": {"uid": 10003, "kinds": None}})
saved = config.INBOX
try:
    config.INBOX = SITES
    check("inbox is a declared kind when set", "inbox" in main.sending_kinds([]))
    config.INBOX = {}
    check("and not otherwise", "inbox" not in main.sending_kinds([]))
finally:
    config.INBOX = saved

print("\n%d checks, %d failed" % (COUNT[0], len(FAILS)))
sys.exit(1 if FAILS else 0)
