"""Postgres on this box (TELEMETRY_POSTGRES=1; dbserver and dbserver-2): OPS-61, with OPS-127's replication
and disk checks. Read-only, through psql on the local socket, as a role with pg_read_all_settings and pg_read_all_stats
and nothing else.

What it reads, once a cycle (one query, answered as one JSON object):
  up                 1 if Postgres answered, 0 if not (the row is still sent, so "down" isn't "quiet")
  in_recovery        1 on a standby, 0 on the primary
  connections        client backends now; connections_max is max_connections
  queries_per_s      committed + rolled-back transactions per second, over a 2 s window in the run
  replication_lag_s  standby: seconds behind the primary's last replayed change (0 when caught up);
                     primary: the slowest streaming replica's replay lag (0 with none)
  streaming          standby: 1 if its WAL receiver is streaming, 0 if not
  replicas_streaming primary: how many replicas are streaming now
  disk_used_percent  of the filesystem holding the data directory
  data_readonly      1 if that filesystem is mounted read-only (dbserver-2's failure, Nov 27)
  mem_used_percent, cpu_percent   the host's, since these boxes run Postgres and little else
And per replication slot, on the primary: active (1/0), retained_bytes (WAL it is holding back) and
wal_status (OPS-143): 0 reserved, 1 extended, 2 unreserved (past max_slot_wal_keep_size, WAL about to be
removed), 3 lost (removed: that standby can't catch up and needs a rebuild). Left out when Postgres gives
none or a value this code doesn't know.

Pane's names: db_<field>{cluster=...} and db_slot_<field>{cluster=..., slot=...}. The cluster label is
TELEMETRY_PG_CLUSTER, or this box's hostname.

Access (README, "Postgres"): role `telemetry`, LOGIN, member of pg_read_all_settings and pg_read_all_stats; pg_hba lets this box's run user
in as `telemetry` over the local socket only, by peer with an ident map. No password anywhere.
"""

import json
import os
import socket
import subprocess

from . import config

PSQL_TIMEOUT_S = 8
RATE_WINDOW_S = 2       # the transaction count is read twice this far apart, in the one psql run
WAL_STATUS = {"reserved": 0, "extended": 1, "unreserved": 2, "lost": 3}
SLOT_LIMIT = 20         # more slots than this is a misconfiguration; don't let it blow up Pane's series

# One statement, one JSON object. Every branch that would fail on the wrong role (pg_current_wal_lsn() on
# a standby) sits inside a CASE on pg_is_in_recovery(), which Postgres evaluates lazily.
QUERY = r"""
select json_build_object(
  'in_recovery', pg_is_in_recovery(),
  'connections', (select count(*) from pg_stat_activity where backend_type = 'client backend'),
  'connections_max', current_setting('max_connections')::int,
  'xacts', (select coalesce(sum(xact_commit + xact_rollback), 0) from pg_stat_database),
  'data_directory', current_setting('data_directory'),
  'receiver', (select status from pg_stat_wal_receiver limit 1),
  'standby_lag_s', case when pg_is_in_recovery() then
      case when pg_last_wal_receive_lsn() is not distinct from pg_last_wal_replay_lsn() then 0
           else extract(epoch from now() - pg_last_xact_replay_timestamp()) end end,
  'replicas', (select coalesce(json_agg(json_build_object(
      'state', state, 'replay_lag_s', extract(epoch from replay_lag))), '[]'::json)
      from pg_stat_replication),
  'slots', case when pg_is_in_recovery() then '[]'::json else (select coalesce(json_agg(json_build_object(
      'name', slot_name, 'active', active, 'wal_status', wal_status,
      'retained', case when restart_lsn is null then null
                       else pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn) end)
      order by slot_name), '[]'::json) from pg_replication_slots) end
)
"""
XACTS = "select coalesce(sum(xact_commit + xact_rollback), 0) from pg_stat_database"


def _psql():
    """(object, problem). Never raises."""
    # Each -c is its own transaction, so the second count is a fresh stats snapshot. The run user may
    # have no writable home (fleet mode's `telemetry` has /nonexistent), so the rate is measured within
    # the run rather than against a state file from the last cycle.
    cmd = ["psql", "-X", "-A", "-t", "-q", "-v", "ON_ERROR_STOP=1",
           "-h", config.PG_SOCKET_DIR, "-U", config.PG_ROLE, "-d", "postgres",
           "-c", QUERY, "-c", "select pg_sleep(%d)" % RATE_WINDOW_S, "-c", XACTS]
    env = {k: v for k, v in os.environ.items() if not k.startswith("PG")}   # no stray PGHOST/PGPASSWORD
    env["PGCONNECT_TIMEOUT"] = "5"
    env["PGAPPNAME"] = "system-telemetry"
    try:
        r = subprocess.run(cmd, capture_output=True, timeout=PSQL_TIMEOUT_S, env=env, text=True)
    except FileNotFoundError:
        return None, "psql isn't installed"
    except subprocess.TimeoutExpired:
        return None, f"psql took longer than {PSQL_TIMEOUT_S} s"
    except Exception as e:  # noqa: BLE001
        return None, f"psql failed to run ({type(e).__name__})"
    if r.returncode != 0:
        first = (r.stderr or "").strip().splitlines()[:1]
        return None, "psql: " + (first[0][:200] if first else f"exit {r.returncode}")
    lines = [x for x in (r.stdout or "").splitlines() if x.strip()]   # pg_sleep prints an empty row
    try:
        obj = json.loads(lines[0]) if lines else None
    except ValueError:
        obj = None
    if not isinstance(obj, dict):
        return None, "psql's answer wasn't the expected JSON"
    try:
        obj["xacts_later"] = int(lines[1]) if len(lines) > 1 else None
    except ValueError:
        obj["xacts_later"] = None
    return obj, ""


def _disk(path):
    """(used_percent, readonly) for the filesystem holding path, or (None, None)."""
    try:
        st = os.statvfs(path)
    except OSError:
        return None, None
    total = st.f_blocks * st.f_frsize
    used = (st.f_blocks - st.f_bfree) * st.f_frsize
    pct = 100.0 * used / total if total else None
    return pct, 1 if st.f_flag & os.ST_RDONLY else 0


def _num(v):
    return v if isinstance(v, (int, float)) and not isinstance(v, bool) else None


def read(host=None):
    """One reading: {"cluster", "fields": {...}, "slots": [{"slot", "active", "retained_bytes"}],
    "problem"}. Never raises. host is linux_host.read_host()'s dict, for the host's CPU and memory."""
    cluster = config.PG_CLUSTER or socket.gethostname().split(".")[0]
    fields, slots = {}, []
    obj, problem = _psql()
    data_dir = config.PG_DATA_DIR_FALLBACK
    if obj is None:
        fields["up"] = 0
    else:
        fields["up"] = 1
        rec = bool(obj.get("in_recovery"))
        fields["in_recovery"] = 1 if rec else 0
        fields["connections"] = _num(obj.get("connections"))
        fields["connections_max"] = _num(obj.get("connections_max"))
        x1, x2 = _num(obj.get("xacts")), _num(obj.get("xacts_later"))
        if x1 is not None and x2 is not None and x2 >= x1:   # a stats reset in between gives no rate
            fields["queries_per_s"] = (x2 - x1) / RATE_WINDOW_S
        if isinstance(obj.get("data_directory"), str) and obj["data_directory"].startswith("/"):
            data_dir = obj["data_directory"]
        replicas = obj.get("replicas") if isinstance(obj.get("replicas"), list) else []
        if rec:
            fields["streaming"] = 1 if obj.get("receiver") == "streaming" else 0
            fields["replication_lag_s"] = _num(obj.get("standby_lag_s"))
        else:
            streaming = [r for r in replicas if isinstance(r, dict) and r.get("state") == "streaming"]
            fields["replicas_streaming"] = len(streaming)
            lags = [_num(r.get("replay_lag_s")) for r in streaming]
            fields["replication_lag_s"] = max([x for x in lags if x is not None], default=0)
            for s in (obj.get("slots") if isinstance(obj.get("slots"), list) else [])[:SLOT_LIMIT]:
                if isinstance(s, dict) and isinstance(s.get("name"), str):
                    slots.append({"slot": s["name"][:63], "active": 1 if s.get("active") else 0,
                                  "retained_bytes": _num(s.get("retained")),
                                  "wal_status": WAL_STATUS.get(s.get("wal_status"))})
    fields["disk_used_percent"], fields["data_readonly"] = _disk(data_dir)
    host = host or {}
    fields["mem_used_percent"] = _num((host.get("ram") or {}).get("pct"))
    loads = [_num(c.get("load_pct")) for c in (host.get("cpus") or []) if isinstance(c, dict)]
    loads = [x for x in loads if x is not None]
    fields["cpu_percent"] = sum(loads) / len(loads) if loads else None
    return {"cluster": cluster, "fields": fields, "slots": slots, "problem": problem}
