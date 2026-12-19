"""llama-server speed and load (OPS-197): each server's Prometheus /metrics, on this box only.

LLAMA_METRICS in .env names the servers:  LLAMA_METRICS=sally=http://127.0.0.1:1234,chandra=http://127.0.0.1:1235
Each server's API key is in secrets/llama_<name>.key (written by llama-key.sh; 0400, the run user's), read
every cycle and sent only to that server's own loopback address. A URL that isn't plain http on 127.0.0.1
or [::1] is refused (not "localhost": a hosts file could point it elsewhere), so the key can never leave
the box. No proxy is used and no redirect is followed (a redirect would resend the key).

What it sends, per server (Pane's names: llm_<field>{server=...}):
  up                         1 if the server answered at all, 0 if not (still sent: "down" isn't "quiet")
  readable                   1 if its metrics were read; 0 when it answered but refused its key (401/403)
                             or sent something unusable
  prompt_tokens_total        counter: prompt tokens processed      } Pane divides the increase of one
  prompt_seconds_total       counter: time spent on them           } by the other: tokens per second
  tokens_predicted_total     counter: tokens generated             }
  tokens_predicted_seconds_total   counter: time spent on them     }
  requests_processing        requests being worked on now
  requests_deferred          requests waiting for a free slot
  n_tokens_max               the largest context it has seen
  n_decode_total, n_busy_slots_per_decode
Other llamacpp: series (speculative decoding) are left out.
"""

import os
import re
import urllib.error
import urllib.request

from . import config

TIMEOUT_S = 3
MAX_BYTES = 256 * 1024
NAME_RE = re.compile(r"[a-z0-9][a-z0-9-]{0,31}\Z")
URL_RE = re.compile(r"http://(127\.0\.0\.1|\[::1\]):([0-9]{1,5})/?\Z")
MAX_SERVERS = 8
FIELDS = ("prompt_tokens_total", "prompt_seconds_total", "tokens_predicted_total",
          "tokens_predicted_seconds_total", "requests_processing", "requests_deferred", "n_tokens_max",
          "n_decode_total", "n_busy_slots_per_decode")
# A metric line with no labels: name, then a number (Prometheus text format).
LINE_RE = re.compile(r"^llamacpp:([a-z_]+)\s+([-+0-9.eEinfINFaN]+)(\s+[0-9]+)?$")


def servers(raw=None):
    """[(name, base_url)] from LLAMA_METRICS, checked; a bad entry is reported and skipped."""
    raw = config.LLAMA_METRICS if raw is None else raw
    out, seen = [], set()
    for entry in [e.strip() for e in raw.split(",") if e.strip()]:
        name, _, url = entry.partition("=")
        name, url = name.strip(), url.strip()
        m = URL_RE.match(url)
        if not NAME_RE.match(name) or name in seen or not m or not 1 <= int(m.group(2)) <= 65535:
            config.report("A LLAMA_METRICS entry was skipped", "read LLAMA_METRICS in .env",
                          "name=http://127.0.0.1:PORT (a lower-case name used once; this box only)",
                          repr(entry[:80]), "fix the entry; the others are still read")
            continue
        if len(out) == MAX_SERVERS:
            config.report("Too many LLAMA_METRICS entries", "read LLAMA_METRICS in .env",
                          f"at most {MAX_SERVERS}", f"{len(out) + 1} or more", "the first ones are read")
            break
        seen.add(name)
        out.append((name, url.rstrip("/")))
    return out


def key_path(name):
    return os.path.join(os.path.dirname(config.PANE_TOKEN_FILE), f"llama_{name}.key")


def _read_key(name):
    """The key, or None after a report. Nothing read from the file is ever put in a message."""
    path = key_path(name)
    try:
        with open(path, "rb") as f:
            raw = f.read(1024)
    except FileNotFoundError:
        return ""        # no key: the server may not use one
    except OSError as e:
        config.report(f"{name}'s llama-server key can't be read", f"open {path}",
                      "a file this user can read", f"{type(e).__name__}: {e.strerror or e}",
                      f"run `sudo ./llama-key.sh {name}` in the install dir. No request was sent.")
        return None
    key = raw.strip()
    if not key or not all(0x21 <= b <= 0x7e for b in key):
        config.report(f"{name}'s llama-server key file doesn't hold a key", f"read {path}",
                      "one key: printable ASCII, no spaces", "something else (contents not shown)",
                      f"run `sudo ./llama-key.sh {name}` again. No request was sent.")
        return None
    return key.decode("ascii")


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def _opener():
    return urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirect)


def parse(text):
    """{field: value} for the FIELDS present in a /metrics answer."""
    out = {}
    for line in text.splitlines():
        m = LINE_RE.match(line.strip())
        if m and m.group(1) in FIELDS:
            try:
                out[m.group(1)] = float(m.group(2))
            except ValueError:
                pass
    return out


def read_one(name, base):
    """{"server", "fields"} for one server; up is 1 when it answered, 0 when it didn't."""
    key = _read_key(name)
    if key is None:          # a bad key file: nothing was asked, so whether it's up is unknown
        return {"server": name, "fields": {"readable": 0}}
    req = urllib.request.Request(base + "/metrics")
    if key:
        req.add_header("Authorization", "Bearer " + key)
    try:
        with _opener().open(req, timeout=TIMEOUT_S) as r:
            body = r.read(MAX_BYTES + 1)
    except urllib.error.HTTPError as e:
        if e.code in (401, 403):
            config.report(f"{name} refused its key", f"GET {base}/metrics", "200 with the metrics",
                          f"HTTP {e.code}", f"the key in {key_path(name)} doesn't match the server's --api-key: "
                          f"run `sudo ./llama-key.sh {name}` with the right one")
            return {"server": name, "fields": {"up": 1, "readable": 0}}
        config.report(f"{name}'s /metrics failed", f"GET {base}/metrics", "200 with the metrics",
                      f"HTTP {e.code}", "check the server runs with --metrics")
        return {"server": name, "fields": {"up": 0, "readable": 0}}
    except (urllib.error.URLError, OSError, ValueError) as e:
        reason = getattr(e, "reason", e)
        config.report(f"{name} didn't answer", f"GET {base}/metrics", "200 with the metrics",
                      f"{type(e).__name__}: {str(reason)[:120]}", f"check its llama-server unit is running on {base}")
        return {"server": name, "fields": {"up": 0, "readable": 0}}
    if len(body) > MAX_BYTES:
        config.report(f"{name}'s /metrics is too big", f"GET {base}/metrics", f"under {MAX_BYTES} bytes",
                      "more", "left out this cycle")
        return {"server": name, "fields": {"up": 1, "readable": 0}}
    fields = parse(body.decode("utf-8", "replace"))
    fields.update(up=1, readable=1)
    return {"server": name, "fields": fields}


def read():
    """One reading per server in LLAMA_METRICS."""
    return [read_one(n, u) for n, u in servers()]
