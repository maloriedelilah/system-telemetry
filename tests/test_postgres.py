"""Postgres collector (OPS-61, OPS-127): readings from a faked psql, the Pane lines, and the failure cases.

Standalone script; the exit status is the verdict (CI runs every tests/test_*.py).
Run from the repo root:  python tests/test_postgres.py
"""
import importlib, json, os, stat, sys, tempfile, types

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from telemetry import config, pane, postgres  # noqa: E402

main = importlib.import_module("telemetry.__main__")   # importing it starts nothing

FAILS, COUNT = [], [0]
TMP = tempfile.mkdtemp(prefix="pg-test-")
BIN = os.path.join(TMP, "bin")
os.makedirs(BIN)
os.environ["XDG_STATE_HOME"] = os.path.join(TMP, "state")
os.environ["PATH"] = BIN + os.pathsep + os.environ["PATH"]
ANSWER = os.path.join(TMP, "answer.json")
ARGS = os.path.join(TMP, "args.txt")
LATER = os.path.join(TMP, "later.txt")


def check(name, cond, got=None):
    COUNT[0] += 1
    if cond:
        print("ok  " + name)
    else:
        FAILS.append(name)
        print("FAIL " + name + ("" if got is None else "\n     got: %r" % (got,)))


def fake_psql(body):
    """Put a psql on PATH that runs body (sh), with $ANSWER and $ARGS set."""
    path = os.path.join(BIN, "psql")
    with open(path, "w") as f:
        f.write("#!/bin/sh\nANSWER='%s'\nARGS='%s'\nLATER='%s'\n%s\n" % (ANSWER, ARGS, LATER, body))
    os.chmod(path, stat.S_IRWXU)


def answer(obj, later=None):
    """What psql prints: the JSON row, pg_sleep's empty row, then the later transaction count."""
    with open(ANSWER, "w") as f:
        json.dump(obj, f)
    with open(LATER, "w") as f:
        f.write("" if later is None else str(later))


OUT = 'cat "$ANSWER"; echo; echo; cat "$LATER"'
fake_psql('printf "%s\\n" "$@" > "$ARGS"; env | grep "^PG" >> "$ARGS"; ' + OUT)
config.PG_CLUSTER = "dbserver"
HOST = {"ram": {"pct": 41.5}, "cpus": [{"load_pct": 10}, {"load_pct": 30}]}
PRIMARY = {"in_recovery": False, "connections": 12, "connections_max": 200, "xacts": 1000,
           "data_directory": TMP, "receiver": None, "standby_lag_s": None,
           "replicas": [{"state": "streaming", "replay_lag_s": 0.4}, {"state": "catchup", "replay_lag_s": 30}],
           "slots": [{"name": "dbserver_2", "active": True, "retained": 16777216, "wal_status": "reserved"},
                     {"name": "old slot,x", "active": False, "retained": 9.3e9, "wal_status": "lost"}]}

print("== the primary")
answer(PRIMARY)
os.environ["PGPASSWORD"] = "should-not-reach-psql"
os.environ["PGHOST"] = "evil.example"
r = postgres.read(HOST)
f = r["fields"]
check("up, and not in recovery", f["up"] == 1 and f["in_recovery"] == 0, f)
check("connections and max", f["connections"] == 12 and f["connections_max"] == 200, f)
check("no later count, no query rate", f.get("queries_per_s") is None, f)
check("replicas_streaming counts only streaming ones", f["replicas_streaming"] == 1, f)
check("replication lag is the slowest streaming replica's", f["replication_lag_s"] == 0.4, f)
check("no 'streaming' field on the primary", "streaming" not in f, f)
check("disk measured on the data directory's filesystem", isinstance(f["disk_used_percent"], float) and f["data_readonly"] == 0, f)
check("host memory and mean CPU", f["mem_used_percent"] == 41.5 and f["cpu_percent"] == 20, f)
check("two slots", [s["slot"] for s in r["slots"]] == ["dbserver_2", "old slot,x"], r["slots"])
check("no problem said", r["problem"] == "", r["problem"])
args = open(ARGS).read()
check("asked over the socket as the telemetry role", "-h\n/var/run/postgresql\n-U\ntelemetry\n" in args, args)
check("no stray PGPASSWORD or PGHOST reaches psql", "should-not-reach" not in args and "evil.example" not in args, args)
check("a connect timeout is set", "PGCONNECT_TIMEOUT=5" in args, args)
del os.environ["PGPASSWORD"], os.environ["PGHOST"]

answer(PRIMARY, later=1040)
r = postgres.read(HOST)
check("transactions per second over the 2 s window", r["fields"]["queries_per_s"] == 20, r["fields"])
check("one psql run: the query, a 2 s pause, the count again", "-c\nselect pg_sleep(2)\n-c\nselect coalesce(sum(" in open(ARGS).read())
answer(PRIMARY, later=10)
r = postgres.read(HOST)
check("a stats reset in the window gives no rate, not a negative one", r["fields"].get("queries_per_s") is None, r["fields"])
answer(PRIMARY, later=1000)
lines = pane.db_lines(postgres.read(HOST))
check("one db line", lines[0].startswith("db,cluster=dbserver up=1,in_recovery=0,connections=12,connections_max=200,"), lines[0])
check("the slot lines, tag-escaped, with wal_status", lines[1] == "db_slot,cluster=dbserver,slot=dbserver_2 active=1,retained_bytes=16777216,wal_status=0"
      and lines[2] == "db_slot,cluster=dbserver,slot=old\\ slot\\,x active=0,retained_bytes=9300000000,wal_status=3", lines[1:])
for word, n in (("reserved", 0), ("extended", 1), ("unreserved", 2), ("lost", 3), ("someday", None), (None, None)):
    answer(dict(PRIMARY, slots=[{"name": "s", "active": True, "retained": 1, "wal_status": word}]), later=1000)
    got = postgres.read(HOST)["slots"][0].get("wal_status")
    check("wal_status %r reads %r" % (word, n), got == n, got)
answer(dict(PRIMARY, slots=[{"name": "s", "active": True, "retained": 1, "wal_status": "someday"}]), later=1000)
check("an unknown wal_status leaves the field out", "wal_status" not in pane.db_lines(postgres.read(HOST))[1])

print("== a standby")
answer({"in_recovery": True, "connections": 3, "connections_max": 200, "xacts": 5, "data_directory": TMP,
        "receiver": "streaming", "standby_lag_s": 2.5, "replicas": [], "slots": []})
f = postgres.read(HOST)["fields"]
check("in recovery, streaming, with its replay lag", f["in_recovery"] == 1 and f["streaming"] == 1 and f["replication_lag_s"] == 2.5, f)
check("no replica count on a standby", "replicas_streaming" not in f, f)
answer({"in_recovery": True, "connections": 3, "connections_max": 200, "xacts": 5, "data_directory": TMP,
        "receiver": None, "standby_lag_s": 600, "replicas": [], "slots": []})
f = postgres.read(HOST)["fields"]
check("a standby whose receiver stopped: streaming=0", f["streaming"] == 0, f)

print("== when Postgres can't be asked")
fake_psql('echo "psql: error: connection to server on socket failed: No such file or directory" >&2; exit 2')
r = postgres.read(HOST)
check("down: up=0, still a reading", r["fields"]["up"] == 0 and r["problem"].startswith("psql: psql: error: connection"), r)
check("the disk is still measured (on the fallback folder)", "disk_used_percent" in r["fields"], r["fields"])
check("and the db line still goes out", pane.db_lines(r)[0].startswith("db,cluster=dbserver up=0"), pane.db_lines(r))
os.remove(os.path.join(BIN, "psql"))
old_path = os.environ["PATH"]
os.environ["PATH"] = BIN
r = postgres.read(HOST)
os.environ["PATH"] = old_path
check("no psql at all: said plainly", r["problem"] == "psql isn't installed" and r["fields"]["up"] == 0, r)
fake_psql("sleep 5")
postgres.PSQL_TIMEOUT_S = 1
r = postgres.read(HOST)
postgres.PSQL_TIMEOUT_S = 8
check("a hung psql is cut off", r["fields"]["up"] == 0 and "longer than" in r["problem"], r["problem"])
fake_psql('echo "not json"')
r = postgres.read(HOST)
check("garbage from psql: up=0, said", r["fields"]["up"] == 0 and "JSON" in r["problem"], r["problem"])

print("== a read-only data disk (dbserver-2, Nov 27)")
fake_psql(OUT)
answer(PRIMARY)
real = os.statvfs
os.statvfs = lambda p: types.SimpleNamespace(f_blocks=100, f_bfree=10, f_frsize=4096, f_flag=os.ST_RDONLY)
f = postgres.read(HOST)["fields"]
os.statvfs = real
check("data_readonly=1, disk 90 %", f["data_readonly"] == 1 and f["disk_used_percent"] == 90, f)

print("== limits")
answer(dict(PRIMARY, slots=[{"name": "s%d" % i + "x" * 100, "active": True, "retained": 1} for i in range(50)]))
r = postgres.read(HOST)
check("at most 20 slots", len(r["slots"]) == 20, len(r["slots"]))
check("slot names cut to 63", all(len(s["slot"]) <= 63 for s in r["slots"]))
answer(dict(PRIMARY, data_directory="relative/path"))
check("a non-absolute data_directory isn't used", postgres.read(HOST)["fields"]["disk_used_percent"] is not None)

print("== what the box says it sends")
config.TELEMETRY_POSTGRES, config.IS_LINUX = True, True
kinds = main.sending_kinds([])
check("db is declared, so a silent Postgres collector is a gap", "db" in kinds, kinds)
check("db_slot isn't (a standby rightly has no slots)", "db_slot" not in kinds, kinds)
config.TELEMETRY_POSTGRES = False
check("not declared when off", "db" not in main.sending_kinds([]))

if FAILS:
    print("%d of %d checks FAILED: %s" % (len(FAILS), COUNT[0], ", ".join(FAILS)))
    sys.exit(1)
print("%d checks passed" % COUNT[0])
