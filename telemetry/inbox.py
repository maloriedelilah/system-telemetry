#!/usr/bin/env python3
"""Site inboxes (OPS-154): apps on this box hand heartbeats and security events to telemetry.

One Pane token per box, held by telemetry; sites hold none (Malorie, Dec 2). And by convention, with
nothing configured per site (Malorie, Dec 4): a site makes its own folder, INBOX_ROOT/<site>/, and
telemetry finds it. A site never waits on telemetry; with no drop folder it simply writes nothing.

The drop folder, INBOX_ROOT (inbox-root.sh makes it at install and on every update): root's (or this
process's user), group telemetry, mode 3753. Any site can create its own folder there but can't list
the drop folder, and the sticky bit stops anyone renaming or removing another's entry. A site's folder
(pane_inbox.py makes it): owned by the site's uid, group telemetry (setgid), mode 2770. Everything is
labelled by the FOLDER's name, which must match SITE_RE before it's used as a Pane label.

Who owns each folder is pinned in INBOX_STATE the first time it's seen (Errata, OPS-154). A folder whose
owner later differs from its pin, from inbox.uid in a site's /opt/<x>/platform.json when one says, or
whose owner is itself in telemetry's group (which can read every site's folder) is refused whole:
folder_ok=0, red on Pane. Pins learned while the state was missing (a reinstall, a lost file) are
counted as re-learned, amber on Pane, since that's when a squatter would win. Two folders with one owner
are counted too (amber): by convention each site runs as its own uid.

Files a site may write (anything else is refused, counted and left alone):
  heartbeat-<component>.json   {"version": 1, "checks": [{"check": "<site>-<component>", "last_ok": <unix s>,
                                "period_s": <s>, "ok": true}]}  -- one check, named for the file. Its age
                                comes from last_ok, never from when it was read, so a stopped site goes
                                late and missed on Pane exactly like any other heartbeat (heartbeats.py rules).
  <kind>.<id>.evt              one security event file, holding a count (1 to 1,000,000). Never rewritten:
                                each has a unique <id>. Deleted only after Pane has taken it (commit()).
Writers create a dot-prefixed temp file in the same folder and rename it into place; dot files are skipped.
Any kind matching EVT_RE is taken (no per-site lists); pane_inbox puts anything else under `unknown`.

How it's read (Errata, #6191 and OPS-154): the drop folder is opened once; each site folder relative to it
with O_DIRECTORY|O_NOFOLLOW, then fstat'd; each file relative to that (dir_fd, O_NOFOLLOW, O_NONBLOCK),
then fstat must show a regular file with one link, owned by the folder's owner, under the size cap.
Contents are never echoed, and file names only by count. Entries in the drop folder that aren't site
folders (files, links, other names) are counted as strays and never followed.

Caps: MAX_SITES folders and MAX_NEW_PINS new pins a cycle (the rest counted and left for later);
MAX_EVENT_FILES event files per site a cycle (the rest wait, never deleted unread).

read() and commit() never raise. Linux only (dir_fd); elsewhere read() returns nothing.
"""

import errno
import json
import os
import re
import stat
import sys
import time

from . import config, heartbeats

try:                        # Unix only. Windows boxes import this module but never read an inbox
    import grp              # (OPS-150), and v1.12.2 crashed there at import (OPS-161).
    import pwd
except ImportError:
    grp = pwd = None

MAX_SITES = 64               # site folders read per cycle
MAX_NEW_PINS = 16            # owners pinned per cycle
MAX_PINS = 256               # pins kept in all
MAX_EVENT_FILES = 500        # event files taken per site per cycle; the rest wait
MAX_HEARTBEATS = 32          # heartbeat files per site
MAX_COUNT = 1_000_000        # one event file's count
EVT_BYTES = 32
HB_BYTES = 4096
PIN_FILE = "inbox-owners.json"
PLATFORM_BYTES = 65536
SITE_RE = re.compile(r"[a-z0-9][a-z0-9-]{0,31}")
EVT_RE = re.compile(r"([a-z0-9_]{1,40})\.[A-Za-z0-9-]{8,64}\.evt")
HB_RE = re.compile(r"heartbeat-([a-z0-9][a-z0-9-]{0,39})\.json")
_CLOEXEC = getattr(os, "O_CLOEXEC", 0)

_said = set()


def _say_once(key, *args):
    if key not in _said:
        _said.add(key)
        config.report(*args)


def _open_dir(path):
    return os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | _CLOEXEC)


def _open_sub(dfd, name):
    return os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | _CLOEXEC, dir_fd=dfd)


def _read_file(dfd, name, owner, cap):
    """The file's bytes and (dev, ino), or None if it isn't a plain, single-link file of the folder's
    owner under the cap. Never follows a link."""
    try:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | _CLOEXEC, dir_fd=dfd)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1 or st.st_uid != owner or st.st_size > cap:
            return None
        data = os.read(fd, cap + 1)
        if len(data) > cap:
            return None
        return data, (st.st_dev, st.st_ino)
    except OSError:
        return None
    finally:
        os.close(fd)


def _root_problem(st):
    """Why the drop folder isn't as inbox-root.sh makes it, or ""."""
    if not stat.S_ISDIR(st.st_mode):
        return "not a directory"
    if st.st_uid not in (0, os.geteuid()):
        return "owned by uid %d, not root" % st.st_uid
    if st.st_gid != os.getegid():
        return "group %d, not telemetry's (%d)" % (st.st_gid, os.getegid())
    if stat.S_IMODE(st.st_mode) != 0o3753:
        return "mode %o, not 3753" % stat.S_IMODE(st.st_mode)
    return ""


def _in_our_group(uid):
    """True when uid is in telemetry's group (primary or listed), so it could read every site's folder."""
    if pwd is None or grp is None:
        return False
    gid = os.getegid()
    try:
        pw = pwd.getpwuid(uid)
    except KeyError:
        return False             # a container uid with no account here can't be in a group here
    if pw.pw_gid == gid:
        return True
    try:
        return pw.pw_name in grp.getgrgid(gid).gr_mem
    except KeyError:
        return False


def _folder_problem(st):
    """Why a site's folder isn't one pane_inbox.py made, or "" (Errata, OPS-154)."""
    if not stat.S_ISDIR(st.st_mode):
        return "not a directory"
    if st.st_uid == 0:
        return "owned by root"
    if st.st_gid != os.getegid():
        return "group %d, not telemetry's (%d)" % (st.st_gid, os.getegid())
    if stat.S_IMODE(st.st_mode) != 0o2770:
        return "mode %o, not 2770" % stat.S_IMODE(st.st_mode)
    if _in_our_group(st.st_uid):
        return "owned by uid %d, which is in telemetry's group and could read every site's inbox" % st.st_uid
    return ""


def _load_pins(state_dir):
    """({site: uid}, True if the file was there and readable)."""
    try:
        fd = os.open(os.path.join(state_dir, PIN_FILE), os.O_RDONLY | os.O_NOFOLLOW | _CLOEXEC)
    except OSError:
        return {}, False
    try:
        with os.fdopen(fd, "rb") as f:
            doc = json.loads(f.read(1 << 20).decode("utf-8"))
    except (OSError, ValueError, UnicodeDecodeError, RecursionError):
        return {}, False
    if not isinstance(doc, dict):
        return {}, False
    pins = {k: v for k, v in doc.items() if isinstance(k, str) and SITE_RE.fullmatch(k)
            and isinstance(v, int) and not isinstance(v, bool) and v > 0}
    return pins, True


def _save_pins(state_dir, pins):
    """Write the pins atomically (temp file, then rename). False if it couldn't."""
    tmp = os.path.join(state_dir, ".%s.%d" % (PIN_FILE, os.getpid()))
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | _CLOEXEC, 0o600)
        try:
            os.write(fd, json.dumps(pins, sort_keys=True).encode("ascii"))
            os.fsync(fd)
        finally:
            os.close(fd)
        os.replace(tmp, os.path.join(state_dir, PIN_FILE))
        return True
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        return False


def platform_uids(sites_root):
    """{site: uid} from inbox.uid in each /opt/<x>/platform.json that has one (optional documentation,
    used only as a cross-check of the owner). Never raises."""
    out = {}
    try:
        names = sorted(os.listdir(sites_root))[:MAX_SITES * 2]
    except OSError:
        return out
    for d in names:
        try:
            fd = os.open(os.path.join(sites_root, d, "platform.json"), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | _CLOEXEC)
        except OSError:
            continue
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode) or st.st_size > PLATFORM_BYTES:
                continue
            doc = json.loads(os.read(fd, PLATFORM_BYTES + 1).decode("utf-8"))
        except (OSError, ValueError, UnicodeDecodeError, RecursionError):
            continue
        finally:
            os.close(fd)
        if not isinstance(doc, dict) or not isinstance(doc.get("inbox"), dict):
            continue
        name, uid = doc.get("name"), doc["inbox"].get("uid")
        if isinstance(name, str) and SITE_RE.fullmatch(name) and isinstance(uid, int) and not isinstance(uid, bool) and uid > 0:
            out.setdefault(name, uid)
    return out


def read(root=None, state_dir=None, sites_root=None, now=None):
    """{"beats": [heartbeat dicts], "events": [(site, kind, count)], "stats": {site: {"waiting", "refused",
    "folder_ok", "owner"}}, "box": {...} or None, "taken": [(site, name, (dev, ino))]}. Pass "taken" to
    commit() once Pane has the lines."""
    root = root or config.INBOX_ROOT
    state_dir = state_dir or config.INBOX_STATE
    sites_root = sites_root or config.SITES_ROOT
    now = time.time() if now is None else now
    out = {"beats": [], "events": [], "stats": {}, "box": None, "taken": []}
    if not sys.platform.startswith("linux") or os.open not in getattr(os, "supports_dir_fd", set()):
        return out
    box = {"ok": 0, "sites": 0, "strays": 0, "over_cap": 0, "relearned": 0, "shared_owner": 0}
    out["box"] = box
    try:
        rfd = _open_dir(root)
    except OSError as e:
        _say_once(("root", type(e).__name__), "The inbox drop folder can't be opened", f"opened {root}",
                  "the folder inbox-root.sh makes (root, telemetry's group, 3753)",
                  f"{type(e).__name__} (missing, or a link)",
                  "the next update makes it; or run sudo ./inbox-root.sh <run user> in the checkout. Sites run regardless")
        return out
    try:
        why = _root_problem(os.fstat(rfd))
        if why:
            _say_once(("root", why), "The inbox drop folder isn't as inbox-root.sh makes it", f"checked {root}",
                      "root's, telemetry's group, mode 3753", why,
                      "the next update puts it right; nothing is read from it until then. Sites run regardless")
            return out
        box["ok"] = 1
        names = sorted(os.listdir(rfd))
        pins, had_state = _load_pins(state_dir)
        documented = platform_uids(sites_root)
        new_pins, owners = 0, {}
        for name in names:
            if not SITE_RE.fullmatch(name):
                box["strays"] += 1
                continue
            if box["sites"] >= MAX_SITES:
                box["over_cap"] += 1
                continue
            try:
                dfd = _open_sub(rfd, name)
            except OSError as e:
                _stray_or_closed(box, out, root, name, e)
                continue
            try:
                st = os.fstat(dfd)
                stats = {"waiting": 0, "refused": 0, "folder_ok": 1, "owner": st.st_uid}
                why = _folder_problem(st)
                pinned = pins.get(name)
                if not why and pinned is None:
                    if new_pins >= MAX_NEW_PINS or len(pins) >= MAX_PINS:
                        box["over_cap"] += 1
                        continue
                    pins[name] = st.st_uid
                    new_pins += 1
                    if not had_state:
                        box["relearned"] += 1
                elif not why and pinned != st.st_uid:
                    why = "owned by uid %d, but uid %d owned it when first seen" % (st.st_uid, pinned)
                if not why and name in documented and documented[name] != st.st_uid:
                    why = "owned by uid %d, but its platform.json says inbox.uid %d" % (st.st_uid, documented[name])
                box["sites"] += 1
                out["stats"][name] = stats
                owners.setdefault(st.st_uid, []).append(name)
                if why:
                    stats["folder_ok"] = 0
                    _say_once(("folder", name, why), "A site's inbox folder can't be trusted",
                              f"checked {root}/{name}", "its first owner, not root and not in telemetry's group, "
                              "telemetry's group, mode 2770", why,
                              "if nobody changed it on purpose, find out who did. To accept the new owner, delete its "
                              f"entry from {state_dir}/{PIN_FILE}. Nothing is read from it until then")
                    continue
                _read_site(dfd, root, name, st.st_uid, stats, out, now)
            finally:
                os.close(dfd)
        box["shared_owner"] = sum(len(v) for v in owners.values() if len(v) > 1)
        # A missing pin file is written even with nothing in it, so "relearned" means the state was there
        # once and went away (a reinstall, a wiped disk), not that this box simply had no sites yet.
        if (new_pins or not had_state) and not _save_pins(state_dir, pins):
            _say_once(("pins", state_dir), "The inbox owners couldn't be saved", f"wrote {state_dir}/{PIN_FILE}",
                      "a folder telemetry can write (inbox-root.sh makes it)", "not writable",
                      "the next update makes it; until then owners are re-learned every cycle (amber on Pane)")
    except OSError as e:
        _say_once(("list", type(e).__name__), "The inbox drop folder can't be read", f"listed {root}",
                  "its site folders", type(e).__name__, "check it's root's, telemetry's group, 3753")
    finally:
        os.close(rfd)
    if box["strays"]:
        _say_once(("strays", box["strays"]), "Stray entries in the inbox drop folder", f"listed {root}",
                  "only site folders named a-z, 0-9 and -", f"{box['strays']} other entr(ies), left alone",
                  "a site wrote outside its own folder; pane_inbox.py never does")
    return out


def _stray_or_closed(box, out, root, name, e):
    """A named entry that couldn't be opened: a file or link is a stray; a folder telemetry may not enter
    (made 0700, say) is a site whose folder is wrong."""
    if e.errno in (errno.ENOTDIR, errno.ELOOP):
        box["strays"] += 1
        return
    box["sites"] += 1
    out["stats"][name] = {"waiting": 0, "refused": 0, "folder_ok": 0, "owner": 0}
    _say_once(("closed", name, type(e).__name__), "A site's inbox folder can't be opened",
              f"opened {root}/{name}", "a folder telemetry's group can read (2770)",
              type(e).__name__, "the site's pane_inbox.py makes it 2770; an old copy may not")


def _read_site(dfd, root, site, owner, stats, out, now):
    """Read one trusted site folder's heartbeats and events into out."""
    beats, evts, totals = 0, 0, {}
    for name in sorted(os.listdir(dfd)):
        if name.startswith("."):
            continue                                    # a writer's temp file, not ready yet
        m = EVT_RE.fullmatch(name)
        if m:
            kind = m.group(1)
            if evts >= MAX_EVENT_FILES:
                stats["waiting"] += 1
                continue
            got = _read_file(dfd, name, owner, EVT_BYTES)
            try:
                n = int(got[0].decode("ascii").strip()) if got else 0
            except (ValueError, UnicodeDecodeError):
                n = 0
            if not 1 <= n <= MAX_COUNT:
                stats["refused"] += 1
                continue
            evts += 1
            totals[kind] = totals.get(kind, 0) + n
            out["taken"].append((site, name, got[1]))
            continue
        m = HB_RE.fullmatch(name)
        if m and beats < MAX_HEARTBEATS:
            got = _read_file(dfd, name, owner, HB_BYTES)
            beat = _heartbeat(got[0] if got else None, f"{site}-{m.group(1)}", now)
            if beat is None:
                stats["refused"] += 1
            else:
                beats += 1
                beat["site"] = site
                out["beats"].append(beat)
            continue
        stats["refused"] += 1
    out["events"] += [(site, k, totals[k]) for k in sorted(totals)]
    if stats["refused"]:
        _say_once(("refused", site, stats["refused"]), "Files refused in a site's inbox",
                  f"read {root}/{site}", "heartbeat-<component>.json and <kind>.<id>.evt files only",
                  f"{stats['refused']} other or malformed file(s) (left in place)",
                  f"the {site} app's writer should only write what pane_inbox.py writes")


def _heartbeat(data, check, now):
    """One heartbeat dict from a status file holding exactly the check its name promises, or None."""
    if data is None:
        return None
    try:
        doc = json.loads(data.decode("utf-8"))
    except (UnicodeDecodeError, ValueError, RecursionError):
        return None
    if not isinstance(doc, dict) or doc.get("version") != 1 or not isinstance(doc.get("checks"), list) \
            or len(doc["checks"]) != 1 or not isinstance(doc["checks"][0], dict) \
            or doc["checks"][0].get("check") != check:
        return None
    c = doc["checks"][0]
    last, period, ok = heartbeats._number(c.get("last_ok")), heartbeats._number(c.get("period_s")), c.get("ok", True)
    if last is None or period is None or period <= 0 or not isinstance(ok, bool) \
            or last > now + heartbeats.FUTURE_SLACK_S:
        return None
    age = max(0.0, now - last)
    return {"check": check, "age_s": round(age), "period_s": round(period), "ok": 1 if ok and age <= period else 0}


def commit(taken, root=None):
    """Delete the event files Pane has taken. Each is unlinked by name only if it's still the same file
    (device and inode) that was read; anything else is left. Never raises; returns how many went."""
    root = root or config.INBOX_ROOT
    gone = 0
    by_site = {}
    for site, name, ident in taken:
        by_site.setdefault(site, []).append((name, ident))
    try:
        rfd = _open_dir(root)
    except OSError:
        return 0
    try:
        for site, items in by_site.items():
            gone += _commit_site(rfd, site, items)
    finally:
        os.close(rfd)
    return gone


def _commit_site(rfd, site, items):
    """Unlink one site's taken files, each only if it's still the file that was read."""
    if not SITE_RE.fullmatch(site):
        return 0
    try:
        dfd = _open_sub(rfd, site)
    except OSError:
        return 0
    gone = 0
    try:
        for name, ident in items:
            try:
                st = os.stat(name, dir_fd=dfd, follow_symlinks=False)
                if (st.st_dev, st.st_ino) == ident:
                    os.unlink(name, dir_fd=dfd)
                    gone += 1
            except OSError:
                pass
    finally:
        os.close(dfd)
    return gone


if __name__ == "__main__":
    r = read()
    print(json.dumps({k: r[k] for k in ("beats", "events", "stats", "box")}, indent=2))
