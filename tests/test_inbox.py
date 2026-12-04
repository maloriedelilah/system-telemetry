"""Site inboxes by convention (OPS-147, OPS-154): telemetry finds each site's folder under the drop
folder with nothing configured, pins its owner, refuses what it can't trust, and makes the Pane lines.

Uses temporary folders. Run as root, site folders are chowned to made-up uids; run unprivileged (CI's
Python job), they're the test user's own, and the "in telemetry's group" check is patched to say no,
since the test user is in its own group.

Standalone script; the exit status is the verdict (CI runs every tests/test_*.py).
Run from the repo root:  python tests/test_inbox.py
"""
import importlib, json, os, sys, tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from telemetry import config, inbox, pane  # noqa: E402

main = importlib.import_module("telemetry.__main__")
FAILS, COUNT = [], [0]
NOW = 1_800_000_000
ROOT = os.geteuid() == 0
REAL_IN_GROUP = inbox._in_our_group
inbox._in_our_group = lambda uid: False


def check(name, cond, got=None):
    COUNT[0] += 1
    if cond:
        print("ok  " + name)
    else:
        FAILS.append(name)
        print("FAIL " + name + ("" if got is None else "\n     got: %r" % (got,)))


class Box:
    """A drop folder as inbox-root.sh makes it, a state folder and an /opt stand-in."""
    def __init__(self):
        base = tempfile.mkdtemp(prefix="inbox-test-")
        self.root = os.path.join(base, "inbox")
        self.state = os.path.join(base, "state")
        self.opt = os.path.join(base, "opt")
        os.mkdir(self.root)
        os.chmod(self.root, 0o3753)
        os.mkdir(self.state, 0o700)
        os.mkdir(self.opt)

    def site(self, name, uid=None, mode=0o2770):
        """A site folder as pane_inbox.py makes it; uid applies only when the test is root."""
        p = os.path.join(self.root, name)
        os.mkdir(p)
        os.chmod(p, mode)
        if ROOT:
            os.chown(p, uid or 10001, os.getegid())
        return p

    def put(self, site, name, text, uid=None):
        p = os.path.join(self.root, site, name)
        with open(p, "w") as f:
            f.write(text)
        if ROOT:
            os.chown(p, uid if uid is not None else os.stat(os.path.join(self.root, site)).st_uid, os.getegid())
        return p

    def read(self):
        return inbox.read(self.root, self.state, self.opt, NOW)

    def pins(self):
        with open(os.path.join(self.state, inbox.PIN_FILE)) as f:
            return json.load(f)


def owner_of(box, site):
    return os.stat(os.path.join(box.root, site)).st_uid


# --- the drop folder ------------------------------------------------------------------------------
b = Box()
r = inbox.read(os.path.join(b.root, "nope"), b.state, b.opt, NOW)
check("no drop folder: box ok=0, nothing read, no raise", r["box"]["ok"] == 0 and r["stats"] == {}, r["box"])
os.chmod(b.root, 0o755)
check("a drop folder not 3753 isn't read (ok=0)", b.read()["box"]["ok"] == 0)
os.chmod(b.root, 0o3753)
link = b.root + "-link"
os.symlink(b.root, link)
check("a drop folder that's a link isn't followed", inbox.read(link, b.state, b.opt, NOW)["box"]["ok"] == 0)
check("an empty drop folder as inbox-root.sh makes it: ok=1, no sites", b.read()["box"] ==
      {"ok": 1, "sites": 0, "strays": 0, "over_cap": 0, "relearned": 0, "shared_owner": 0}, b.read()["box"])
check("and the pin file is written empty, so a box's first site isn't 're-learned'", b.pins() == {}, b.pins())
b.site("amazonapi", 10001)
r = b.read()
check("a site that starts after that is pinned, not counted as re-learned", r["box"]["relearned"] == 0
      and b.pins() == {"amazonapi": owner_of(b, "amazonapi")}, (r["box"], b.pins()))

# --- discovery, events and heartbeats, nothing configured ------------------------------------------
b = Box()
b.site("amazonapi", 10001)
b.site("mindboard", 10002)
b.put("amazonapi", "failed_signin.aaaaaaaa.evt", "3\n")
b.put("amazonapi", "failed_signin.bbbbbbbb.evt", "2")
b.put("amazonapi", "made_up.cccccccc.evt", "1")                  # no kinds list: any well-formed kind
b.put("amazonapi", ".failed_signin.dddddddd.evt.tmp", "9")       # a writer's temp file
b.put("amazonapi", "failed_signin.ffffffff.evt", "0")            # a count of 0
b.put("amazonapi", "failed_signin.gggggggg.evt", "2000000")      # over the cap
b.put("amazonapi", "failed_signin.hhhhhhhh.evt", "lots")         # not a number
b.put("amazonapi", "notes.txt", "hello")                         # not an inbox name
b.put("mindboard", "pending_cap.jjjjjjjj.evt", "4")
os.symlink(os.path.join(b.root, "amazonapi", "made_up.cccccccc.evt"), os.path.join(b.root, "amazonapi", "made_up.kkkkkkkk.evt"))
b.put("mindboard", "pending_cap.mmmmmmmm.evt", "1")
os.link(os.path.join(b.root, "mindboard", "pending_cap.mmmmmmmm.evt"), os.path.join(b.root, "mindboard", "pending_cap.llllllll.evt"))
b.put("mindboard", "heartbeat-api.json", json.dumps({"version": 1, "checks": [
    {"check": "mindboard-api", "last_ok": NOW - 10, "period_s": 60, "ok": True}]}))
b.put("mindboard", "heartbeat-worker.json", json.dumps({"version": 1, "checks": [
    {"check": "amazonapi-worker", "last_ok": NOW - 10, "period_s": 60, "ok": True}]}))   # speaks for another site
r = b.read()
check("both folders found with nothing configured", sorted(r["stats"]) == ["amazonapi", "mindboard"], r["stats"])
check("events summed per kind, any well-formed kind taken",
      sorted(r["events"]) == [("amazonapi", "failed_signin", 5), ("amazonapi", "made_up", 1), ("mindboard", "pending_cap", 4)],
      r["events"])
check("bad counts, a stray name, a link, both names of a hard link and another site's heartbeat are refused",
      r["stats"]["amazonapi"]["refused"] == 5 and r["stats"]["mindboard"]["refused"] == 3,
      (r["stats"]["amazonapi"], r["stats"]["mindboard"]))
check("the heartbeat is taken and labelled by its folder", [(x["check"], x["site"]) for x in r["beats"]]
      == [("mindboard-api", "mindboard")], r["beats"])
check("each site's owner is reported", r["stats"]["amazonapi"]["owner"] == owner_of(b, "amazonapi"))
check("folder_ok=1 for both", r["stats"]["amazonapi"]["folder_ok"] == 1 and r["stats"]["mindboard"]["folder_ok"] == 1)
check("taken lists only the files read", len(r["taken"]) == 4, r["taken"])

# --- commit ----------------------------------------------------------------------------------------
b.put("amazonapi", ".replacement", "1")                          # replaced after it was read, renamed over it
os.replace(os.path.join(b.root, "amazonapi", ".replacement"), os.path.join(b.root, "amazonapi", "made_up.cccccccc.evt"))
gone = inbox.commit(r["taken"], b.root)
left = sorted(os.listdir(os.path.join(b.root, "amazonapi")))
check("commit deletes what Pane took, but not a file replaced since", gone == 3 and "made_up.cccccccc.evt" in left
      and "failed_signin.aaaaaaaa.evt" not in left, (gone, left))
check("commit refuses a site name that isn't a label", inbox.commit([("../x", "a.aaaaaaaa.evt", (0, 0))], b.root) == 0)

# --- strays in the drop folder ---------------------------------------------------------------------
b = Box()
b.site("write", 10001)
with open(os.path.join(b.root, "a-file"), "w") as f:
    f.write("x")
os.symlink(os.path.join(b.root, "write"), os.path.join(b.root, "evil-link"))
os.mkdir(os.path.join(b.root, "Bad_Name"))
os.mkdir(os.path.join(b.root, ".hidden"))
os.mkdir(os.path.join(b.root, "x" * 40))                          # too long for a label
r = b.read()
check("strays (a file, a link, bad names) are counted, never read or labelled",
      r["box"]["strays"] == 5 and sorted(r["stats"]) == ["write"], (r["box"], sorted(r["stats"])))

# --- folders that can't be trusted -----------------------------------------------------------------
b = Box()
b.site("nosetgid", 10001, mode=0o770)
b.site("tooopen", 10002, mode=0o2777)
b.put("nosetgid", "pending_cap.aaaaaaaa.evt", "1")
r = b.read()
check("a folder not 2770 is refused whole (folder_ok=0, nothing read)",
      r["stats"]["nosetgid"]["folder_ok"] == 0 and r["stats"]["tooopen"]["folder_ok"] == 0 and r["events"] == [], r)
b = Box()
b.site("ingroup", 10003)
b.put("ingroup", "pending_cap.aaaaaaaa.evt", "1")
inbox._in_our_group = lambda uid: True
r = b.read()
inbox._in_our_group = lambda uid: False
check("an owner in telemetry's group is refused (it could read every site's inbox)",
      r["stats"]["ingroup"]["folder_ok"] == 0 and r["events"] == [], r["stats"])
if ROOT:
    b = Box()
    b.site("rooted", 10004)
    os.chown(os.path.join(b.root, "rooted"), 0, os.getegid())
    check("a root-owned folder is refused", b.read()["stats"]["rooted"]["folder_ok"] == 0)
    b = Box()
    b.site("othergroup", 10005)
    os.chown(os.path.join(b.root, "othergroup"), 10005, os.getegid() + 1)
    check("a folder not in telemetry's group is refused", b.read()["stats"]["othergroup"]["folder_ok"] == 0)
check("the real group check: a uid with no account here is in no group", REAL_IN_GROUP(987654) is False)

# --- the owner pin ---------------------------------------------------------------------------------
b = Box()
b.site("amazonapi", 10001)
b.site("mindboard", 10002)
r = b.read()
check("first sight with no state: both pinned, counted as re-learned (amber)", r["box"]["relearned"] == 2
      and b.pins() == {"amazonapi": owner_of(b, "amazonapi"), "mindboard": owner_of(b, "mindboard")}, (r["box"], b.pins()))
check("the pin file is 0600", oct(os.stat(os.path.join(b.state, inbox.PIN_FILE)).st_mode & 0o777) == "0o600")
r = b.read()
check("next cycle: nothing re-learned", r["box"]["relearned"] == 0, r["box"])
pins = b.pins()
pins["amazonapi"] = 55555
with open(os.path.join(b.state, inbox.PIN_FILE), "w") as f:
    json.dump(pins, f)
b.put("amazonapi", "failed_signin.aaaaaaaa.evt", "1")
r = b.read()
check("an owner that differs from its pin is refused (red), nothing read",
      r["stats"]["amazonapi"]["folder_ok"] == 0 and r["events"] == [] and r["stats"]["mindboard"]["folder_ok"] == 1, r["stats"])
check("the pin isn't overwritten by the new owner", b.pins()["amazonapi"] == 55555)
os.unlink(os.path.join(b.state, inbox.PIN_FILE))
r = b.read()
check("pins lost (reinstall): re-learned again, amber", r["box"]["relearned"] == 2, r["box"])
with open(os.path.join(b.state, inbox.PIN_FILE), "w") as f:
    f.write("{not json")
check("an unreadable pin file counts as lost", b.read()["box"]["relearned"] == 2)

b = Box()
b.site("amazonapi", 10001)
os.chmod(b.state, 0o500)
if not ROOT:   # root writes regardless of mode
    r = b.read()
    check("pins that can't be saved: reported, and re-learned again next cycle", b.read()["box"]["relearned"] == 1, r["box"])
os.chmod(b.state, 0o700)

# --- platform.json's inbox.uid as a cross-check ----------------------------------------------------
b = Box()
b.site("metaapi", 10001)
os.makedirs(os.path.join(b.opt, "authortools-metaapi"))
with open(os.path.join(b.opt, "authortools-metaapi", "platform.json"), "w") as f:
    json.dump({"name": "metaapi", "inbox": {"uid": owner_of(b, "metaapi") + 1}}, f)
check("an owner that differs from platform.json's inbox.uid is refused", b.read()["stats"]["metaapi"]["folder_ok"] == 0)
with open(os.path.join(b.opt, "authortools-metaapi", "platform.json"), "w") as f:
    json.dump({"name": "metaapi", "inbox": {"uid": owner_of(b, "metaapi")}}, f)
os.unlink(os.path.join(b.state, inbox.PIN_FILE)) if os.path.exists(os.path.join(b.state, inbox.PIN_FILE)) else None
check("a matching inbox.uid passes", b.read()["stats"]["metaapi"]["folder_ok"] == 1)
check("platform_uids skips junk, sizes and links", inbox.platform_uids(os.path.join(b.opt, "nope")) == {}
      and inbox.platform_uids(b.opt) == {"metaapi": owner_of(b, "metaapi")})

# --- shared owners and caps ------------------------------------------------------------------------
b = Box()
b.site("amazonapi", 10001)
b.site("metaapi", 10001)
b.site("mindboard", 10002)
r = b.read()
shared = 3 if not ROOT else 2      # unprivileged, every folder is the test user's
check("two folders with one owner are counted (amber)", r["box"]["shared_owner"] == shared, r["box"])

b = Box()
for i, n in enumerate(("a1", "a2", "a3")):
    b.site(n, 10001 + i)
saved = inbox.MAX_SITES, inbox.MAX_NEW_PINS
inbox.MAX_SITES = 2
r = b.read()
check("past MAX_SITES the rest are counted, not read", r["box"]["sites"] == 2 and r["box"]["over_cap"] == 1, r["box"])
inbox.MAX_SITES = saved[0]
b = Box()
for i, n in enumerate(("b1", "b2", "b3")):
    b.site(n, 10001 + i)
inbox.MAX_NEW_PINS = 1
r = b.read()
check("past MAX_NEW_PINS a cycle the rest wait unpinned", len(b.pins()) == 1 and r["box"]["over_cap"] == 2, (b.pins(), r["box"]))
r = b.read()
check("and are pinned on later cycles", len(b.pins()) == 2)
inbox.MAX_SITES, inbox.MAX_NEW_PINS = saved

b = Box()
b.site("busy", 10001)
for c in "abc":
    b.put("busy", "pending_cap.%s.evt" % (c * 8), "1")
saved = inbox.MAX_EVENT_FILES
inbox.MAX_EVENT_FILES = 2
r = b.read()
inbox.MAX_EVENT_FILES = saved
check("past MAX_EVENT_FILES a site's files wait (counted, not deleted)",
      r["stats"]["busy"]["waiting"] == 1 and r["events"] == [("busy", "pending_cap", 2)], r)

# --- Pane lines ------------------------------------------------------------------------------------
b = Box()
b.site("mindboard", 10002)
b.put("mindboard", "pending_cap.aaaaaaaa.evt", "2")
r = b.read()
lines = pane.inbox_lines(r)
check("a security_event line per kind", "security_event,site=mindboard,kind=pending_cap count=2" in lines, lines)
want = "inbox,site=mindboard waiting=0,refused=0,folder_ok=1,owner=%d" % owner_of(b, "mindboard")
check("an inbox line per site, with its owner", want in lines, lines)
check("one inbox_root line for the drop folder",
      "inbox_root ok=1,sites=1,strays=0,over_cap=0,relearned=1,shared_owner=0" in lines, lines)
check("no reading, no lines", pane.inbox_lines(None) == [] and pane.inbox_lines({"box": None}) == [])

# --- elsewhere -------------------------------------------------------------------------------------
real = sys.platform
sys.platform = "win32"
try:
    r = inbox.read(b.root, b.state, b.opt, NOW)
finally:
    sys.platform = real
check("off Linux: nothing read and no inbox_root line", r["box"] is None and pane.inbox_lines(r) == [])
old = (config.TELEMETRY_HOST, config.IS_LINUX)
config.TELEMETRY_HOST, config.IS_LINUX = 1, True
check("telemetry never lists inbox as a kind it sends (sites come and go with no gap)",
      "inbox" not in main.sending_kinds([]))
config.TELEMETRY_HOST, config.IS_LINUX = old

print("\n%d checks, %d failed" % (COUNT[0], len(FAILS)))
sys.exit(1 if FAILS else 0)
