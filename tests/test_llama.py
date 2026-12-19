"""llama-server speed and load (OPS-197): a fake llama-server on this box, its key, and the failure cases.

Standalone script; the exit status is the verdict (CI runs every tests/test_*.py).
Run from the repo root:  python tests/test_llama.py
"""
import contextlib, importlib, io, os, sys, tempfile, threading
from http.server import BaseHTTPRequestHandler, HTTPServer

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from telemetry import config, llama, pane  # noqa: E402

main = importlib.import_module("telemetry.__main__")   # importing it starts nothing

FAILS, COUNT = [], [0]
TMP = tempfile.mkdtemp(prefix="llama-test-")
KEY = "sk-llama-FAKE-0123456789abcdef"
config.PANE_TOKEN_FILE = os.path.join(TMP, "pane_token")


def check(name, cond, got=None):
    COUNT[0] += 1
    if cond:
        print("ok  " + name)
    else:
        FAILS.append(name)
        print("FAIL " + name + ("" if got is None else "\n     got: %r" % (got,)))


METRICS = """# HELP llamacpp:prompt_tokens_total Number of prompt tokens processed.
# TYPE llamacpp:prompt_tokens_total counter
llamacpp:prompt_tokens_total 123456
llamacpp:prompt_seconds_total 98.5
llamacpp:tokens_predicted_total 4567
llamacpp:tokens_predicted_seconds_total 210.25
llamacpp:prompt_tokens_seconds 1253.6
llamacpp:requests_processing 1
llamacpp:requests_deferred 2
llamacpp:n_tokens_max 61234
llamacpp:n_decode_total 9000
llamacpp:n_busy_slots_per_decode 1
llamacpp:spec_decode_num_accepted_tokens_per_pos_total{position="0"} 5
"""


class Server:
    """A fake llama-server: answers /metrics when the right key is sent; records what it was sent."""

    def __init__(self, key=KEY, status=200, body=METRICS, location=None):
        self.seen = []
        outer = self

        class H(BaseHTTPRequestHandler):
            def do_GET(self):
                outer.seen.append((self.path, self.headers.get("Authorization")))
                if location:
                    self.send_response(302)
                    self.send_header("Location", location)
                    self.end_headers()
                    return
                if key and self.headers.get("Authorization") != "Bearer " + key:
                    self.send_response(401)
                    self.end_headers()
                    return
                self.send_response(status)
                self.end_headers()
                self.wfile.write(body.encode())

            def log_message(self, *a):
                pass

        self.httpd = HTTPServer(("127.0.0.1", 0), H)
        self.port = self.httpd.server_address[1]
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def url(self):
        return "http://127.0.0.1:%d" % self.port

    def stop(self):
        self.httpd.shutdown()


def put_key(name, value=KEY, mode=0o400):
    p = llama.key_path(name)
    if os.path.exists(p):
        os.chmod(p, 0o600)
        os.remove(p)
    if value is not None:
        with open(p, "w") as f:
            f.write(value)
        os.chmod(p, mode)


ALL_ERR = []


def quietly(fn, *a):
    err = io.StringIO()
    with contextlib.redirect_stderr(err):
        r = fn(*a)
    ALL_ERR.append(err.getvalue())
    return r, err.getvalue()


print("== which servers")
got, err = quietly(llama.servers, "sally=http://127.0.0.1:1234, chandra=http://127.0.0.1:1235/,"
                   "six=http://[::1]:1236")
check("good entries are read, trailing / dropped", got == [("sally", "http://127.0.0.1:1234"),
                                                         ("chandra", "http://127.0.0.1:1235"),
                                                         ("six", "http://[::1]:1236")], got)
for bad in ("x=http://10.0.0.5:1234", "x=http://localhost:1234", "x=https://127.0.0.1:1234",
            "x=http://127.0.0.1:1234/metrics", "x=http://user@127.0.0.1:1234", "X=http://127.0.0.1:1",
            "x", "=http://127.0.0.1:1", "x=http://127.0.0.1:0", "x=http://127.0.0.1:99999",
            "x=http://127.0.0.1.evil.example:80", "x=http://127.0.0.2:1234"):
    got, err = quietly(llama.servers, bad)
    check("refused: %s" % bad, got == [] and "skipped" in err, (got, err))
got, err = quietly(llama.servers, "a=http://127.0.0.1:1,a=http://127.0.0.1:2")
check("a name used twice: the second is skipped", got == [("a", "http://127.0.0.1:1")], got)
got, err = quietly(llama.servers, ",".join("s%d=http://127.0.0.1:%d" % (i, 1000 + i) for i in range(10)))
check("at most 8 servers", len(got) == 8 and "Too many" in err, (len(got), err))

print("== a server that answers")
s = Server()
put_key("sally")
r, err = quietly(llama.read_one, "sally", s.url())
f = r["fields"]
check("up and readable", f.get("up") == 1 and f.get("readable") == 1, f)
check("the counters and gauges are read", f.get("prompt_tokens_total") == 123456 and
      f.get("tokens_predicted_seconds_total") == 210.25 and f.get("requests_deferred") == 2 and
      f.get("n_tokens_max") == 61234, f)
check("only the listed fields (no averages, no labelled series)", set(f) <= set(llama.FIELDS) | {"up", "readable"} and
      "prompt_tokens_seconds" not in f, sorted(f))
check("the key went to /metrics as a bearer token", s.seen == [("/metrics", "Bearer " + KEY)], s.seen)
check("nothing reported", err == "", err)
line = pane.llm_lines([r])
check("Pane gets one llm line tagged by server", len(line) == 1 and line[0].startswith("llm,server=sally up=1,readable=1,"
      "prompt_tokens_total=123456,"), line)

print("== the wrong key")
put_key("sally", "sk-llama-WRONG-0000000000")
r, err = quietly(llama.read_one, "sally", s.url())
check("401: up (it answered) but not readable", r["fields"] == {"up": 1, "readable": 0}, r)
check("reported, and the key isn't in the report", "refused its key" in err and "WRONG" not in err, err)

print("== no key file, a bad key file")
put_key("sally", None)
s.seen.clear()
r, err = quietly(llama.read_one, "sally", Server(key=None).url())
check("no key file: asked with no Authorization (a server without --api-key)", r["fields"].get("readable") == 1, r)
put_key("sally", "has a space inside")
s.seen.clear()
r, err = quietly(llama.read_one, "sally", s.url())
check("a key with spaces: nothing asked, not readable", s.seen == [] and r["fields"] == {"readable": 0}, (s.seen, r))
check("and its contents aren't in the report", "space inside" not in err and "contents not shown" in err, err)
put_key("sally", KEY, mode=0o000)
if os.geteuid() != 0:   # root reads anything
    r, err = quietly(llama.read_one, "sally", s.url())
    check("an unreadable key file: nothing asked", r["fields"] == {"readable": 0} and "can't be read" in err, (r, err))
put_key("sally")

print("== a server that's down, or odd")
dead = Server()
url = dead.url()
dead.stop()
dead.httpd.server_close()
r, err = quietly(llama.read_one, "sally", url)
check("down: up=0, reported", r["fields"] == {"up": 0, "readable": 0} and "didn't answer" in err, (r, err))
r, err = quietly(llama.read_one, "sally", Server(status=500).url())
check("HTTP 500: up=0", r["fields"] == {"up": 0, "readable": 0} and "failed" in err, (r, err))
r, err = quietly(llama.read_one, "sally", Server(body="x" * (llama.MAX_BYTES + 10)).url())
check("too big: answered, not readable", r["fields"] == {"up": 1, "readable": 0} and "too big" in err, (r, err))
r, err = quietly(llama.read_one, "sally", Server(body="<html>nope</html>").url())
check("no metrics in it: readable but no fields", r["fields"] == {"up": 1, "readable": 1}, r)

print("== the key never leaves for anywhere else")
elsewhere = Server(key=None)
bouncer = Server(location=elsewhere.url() + "/metrics")
r, err = quietly(llama.read_one, "sally", bouncer.url())
check("a redirect isn't followed", elsewhere.seen == [] and r["fields"].get("readable") == 0, (elsewhere.seen, r))
proxy = Server(key=None)
os.environ["http_proxy"] = os.environ["HTTP_PROXY"] = proxy.url()
os.environ.pop("no_proxy", None), os.environ.pop("NO_PROXY", None)
r, err = quietly(llama.read_one, "sally", s.url())
check("a proxy in the environment isn't used", proxy.seen == [] and r["fields"].get("readable") == 1, (proxy.seen, r))
del os.environ["http_proxy"], os.environ["HTTP_PROXY"]
check("no report anywhere above held a key", ALL_ERR and not any(KEY in e or "WRONG-0000" in e for e in ALL_ERR))

print("== wired into the run")
config.LLAMA_METRICS = "sally=" + s.url()
check("sending_kinds lists llm when servers are set", "llm" in main.sending_kinds([]))
config.LLAMA_METRICS = ""
check("and not when they aren't", "llm" not in main.sending_kinds([]))
config.LLAMA_METRICS = "sally=%s,chandra=%s" % (s.url(), Server().url())
put_key("chandra")
got = llama.read()
check("both servers, in order", [x["server"] for x in got] == ["sally", "chandra"] and
      all(x["fields"]["readable"] == 1 for x in got), got)
config.LLAMA_METRICS = ""

print()
print("%d/%d checks passed" % (COUNT[0] - len(FAILS), COUNT[0]))
sys.exit(1 if FAILS else 0)
