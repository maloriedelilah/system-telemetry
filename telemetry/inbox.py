#!/usr/bin/env python3
"""Site inboxes (OPS-147): apps on this box hand heartbeats and security events to telemetry.

One Pane token per box, held by telemetry; sites hold none (Malorie, Dec 2). Each site the box runs gets
a folder, INBOX_ROOT/<site>/, made by `install.sh --inbox site:uid[:kinds]`: owned by the site's uid,
group telemetry, mode 2770, and bind-mounted read-write into that site's container alone. The site
writes small files there with pane_inbox.py (pane repo, vendored); each cycle this module reads them
and the cycle sends them to Pane with the box's token. Everything is labelled by the FOLDER's name,
so a site can never speak as another one.

Files a site may write (anything else is refused, counted and left alone):
  heartbeat-<component>.json   {"version": 1, "checks": [{"check": "<site>-<component>", "last_ok": <unix s>,
                                "period_s": <s>, "ok": true}]}  -- one check, named for the file. Its age
                                comes from last_ok, never from when it was read, so a stopped site goes
                                late and missed on Pane exactly like any other heartbeat (heartbeats.py rules).
  <kind>.<id>.evt              one security event file, holding a count (1 to 1,000,000). Never rewritten:
                                each has a unique <id>. Deleted only after Pane has taken it (commit()).
Writers create a dot-prefixed temp file in the same folder and rename it into place; dot files are skipped.

How a file is read (Errata, General #6191): the folder is opened once with O_NOFOLLOW and each file
relative to it (dir_fd, O_NOFOLLOW, O_NONBLOCK); then fstat must show a regular file with one link, owned
by the folder's owner, under the size cap. INBOX_ROOT itself must not be writable by group or others,
so a site can't swap its folder for a link. Contents are never echoed, and file names only by count.

A site folder must also still be what install.sh made: the configured uid, telemetry's group, mode 2770.
One that isn't (chowned to another uid, say) is refused whole and reported, with folder_ok=0 on Pane.
The kind `unknown` is always taken, even with a kinds list: it's where pane_inbox puts an off-list kind.

Floods: at most MAX_EVENT_FILES event files per site are taken a cycle; the rest wait for the next (never
deleted unread), and `inbox,site=<s> waiting=<n>,refused=<n>,folder_ok=<1|0>` tells Pane how many are waiting.

read() and commit() never raise. Linux only (dir_fd); elsewhere read() reports once and returns nothing.
"""

import json
import os
import re
import stat
import sys
import time

from . import config, heartbeats

MAX_EVENT_FILES = 500        # event files taken per site per cycle; the rest wait
MAX_HEARTBEATS = 32          # heartbeat files per site
MAX_COUNT = 1_000_000        # one event file's count
EVT_BYTES = 32
HB_BYTES = 4096
EVT_RE = re.compile(r"([a-z0-9_]{1,40})\.[A-Za-z0-9-]{8,64}\.evt")
HB_RE = re.compile(r"heartbeat-([a-z0-9][a-z0-9-]{0,39})\.json")

_said = set()


def _say_once(key, *args):
    if key not in _said:
        _said.add(key)
        config.report(*args)


def _open_dir(path):
    return os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0))


def _read_file(dfd, name, owner, cap):
    """The file's bytes and (dev, ino), or None if it isn't a plain, single-link file of the folder's
    owner under the cap. Never follows a link."""
    try:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | getattr(os, "O_CLOEXEC", 0), dir_fd=dfd)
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


def _root_ok(root):
    """INBOX_ROOT exists, is a real folder, belongs to root or this process's user, and isn't writable by
    group or others."""
    try:
        st = os.lstat(root)
    except OSError:
        return False
    return (stat.S_ISDIR(st.st_mode) and not (st.st_mode & (stat.S_IWGRP | stat.S_IWOTH))
            and st.st_uid in (0, os.geteuid()))


def _folder_problem(st, uid):
    """Why a site folder doesn't match what install.sh made for it, or "" (Errata, OPS-147: a folder
    chowned to another uid must not be trusted with whatever its new owner writes)."""
    if st.st_uid != uid:
        return "owned by uid %d, not the configured %d" % (st.st_uid, uid)
    if st.st_gid != os.getegid():
        return "group %d, not telemetry's (%d)" % (st.st_gid, os.getegid())
    if stat.S_IMODE(st.st_mode) != 0o2770:
        return "mode %o, not 2770" % stat.S_IMODE(st.st_mode)
    return ""


def read(sites=None, root=None, now=None):
    """{"beats": [heartbeat dicts], "events": [(site, kind, count)], "stats": {site: {"waiting", "refused"}},
    "taken": [(site, name, (dev, ino))]}. Pass "taken" to commit() once Pane has the lines."""
    sites = config.INBOX if sites is None else sites
    root = root or config.INBOX_ROOT
    now = time.time() if now is None else now
    out = {"beats": [], "events": [], "stats": {}, "taken": []}
    if not sites:
        return out
    if not sys.platform.startswith("linux") or os.open not in getattr(os, "supports_dir_fd", set()):
        _say_once("platform", "Site inboxes aren't read on this system", "read TELEMETRY_INBOX",
                  "Linux", sys.platform, "remove TELEMETRY_INBOX from .env on this box; inboxes are Linux only for now")
        return out
    if not _root_ok(root):
        _say_once(("root", root), "The inbox folder isn't safe to read", f"checked {root}",
                  "a real folder (not a link) that only telemetry and root can write",
                  "missing, a link, or writable by group or others",
                  "rerun install.sh with your --inbox options, which makes it 0755 and owned by telemetry")
        return out
    for site in sorted(sites):
        allowed = sites[site].get("kinds")
        stats = {"waiting": 0, "refused": 0, "folder_ok": 1}
        out["stats"][site] = stats
        try:
            dfd = _open_dir(os.path.join(root, site))
        except OSError as e:
            _say_once(("site", site, type(e).__name__), "A site's inbox folder can't be opened",
                      f"opened {root}/{site}", "the folder install.sh --inbox made",
                      f"{type(e).__name__} (missing, or a link)", f"rerun install.sh with --inbox {site}:<uid>")
            continue
        try:
            st_dir = os.fstat(dfd)
            why = _folder_problem(st_dir, sites[site].get("uid"))
            if why:
                _say_once(("folder", site, why), "A site's inbox folder isn't as install.sh made it",
                          f"checked {root}/{site}", f"uid {sites[site].get('uid')}, telemetry's group, mode 2770",
                          why, f"if nobody changed it on purpose, find out who did; then rerun install.sh with "
                               f"--inbox {site}:<uid>. Nothing is read from it until then")
                stats["folder_ok"] = 0
                continue
            owner = st_dir.st_uid
            names = sorted(os.listdir(dfd))
            beats, evts = 0, 0
            totals = {}
            for name in names:
                if name.startswith("."):
                    continue                                    # a writer's temp file, not ready yet
                m = EVT_RE.fullmatch(name)
                if m:
                    kind = m.group(1)
                    # unknown is always taken: pane_inbox maps an off-list kind to it, and a counted unknown
                    # event is the signal standards:alerts wants, not a file refused forever (Errata).
                    if allowed is not None and kind not in allowed and kind != "unknown":
                        stats["refused"] += 1
                        continue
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
        except OSError as e:
            _say_once(("list", site, type(e).__name__), "A site's inbox folder can't be read",
                      f"listed {root}/{site}", "its files", type(e).__name__,
                      "check the folder's owner and mode (2770, site uid, group telemetry)")
        finally:
            os.close(dfd)
        if stats["refused"]:
            _say_once(("refused", site, stats["refused"]), "Files refused in a site's inbox",
                      f"read {root}/{site}", "heartbeat-<component>.json and <kind>.<id>.evt files only",
                      f"{stats['refused']} other or malformed file(s) (left in place)",
                      f"the {site} app's writer should only write what pane_inbox.py writes")
    return out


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
    for site, items in by_site.items():
        try:
            dfd = _open_dir(os.path.join(root, site))
        except OSError:
            continue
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
    print(json.dumps({k: r[k] for k in ("beats", "events", "stats")}, indent=2))
