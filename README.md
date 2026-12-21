# system-telemetry

Cross-platform GPU + host telemetry for the homelab fleet. Reads NVIDIA cards
(`nvidia-smi`) and Windows host sensors (LibreHardwareMonitor), publishes to
Mosquitto with Home Assistant MQTT discovery so everything auto-appears in HA,
and (optionally) pushes the same readings to [Pane](#pane).

One codebase, one `.env` schema, one install path per OS. No per-machine folder
drift, no hand-edited copies. The repo is **private** (it describes too much of the
fleet to publish); each box is a checkout of a release tag, read with its own deploy key.

## First install (once per box)

The repo is private. Each box reads it over SSH with **its own read-only deploy key**, the
same way every app reaches its box (OPS-19). Prime will do this when it provisions boxes;
until then it's a one-time setup per box.

**1. Make the box's key** (Linux, as root):

```bash
sudo install -d -m 700 /etc/telemetry
sudo ssh-keygen -q -t ed25519 -N '' -C "telemetry@$(hostname)" -f /etc/telemetry/deploy_key
sudo cat /etc/telemetry/deploy_key.pub
```

On Windows, in an **elevated Git Bash** (the key lives beside the Pane token):

```bash
mkdir -p /c/ProgramData/telemetry/secrets
icacls 'C:\ProgramData\telemetry\secrets' /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F'
icacls 'C:\ProgramData\telemetry\secrets' /setowner '*S-1-5-32-544'
ssh-keygen -q -t ed25519 -N '' -C "telemetry@$(hostname)" -f /c/ProgramData/telemetry/secrets/deploy_key
cat /c/ProgramData/telemetry/secrets/deploy_key.pub
```

**2. Add the `.pub`** on GitHub: the repo's Settings → Deploy keys → Add deploy key. Title it
with the box's name, and leave **Allow write access** off.

**3. Clone and install.** GitHub's host key is pinned, so ssh never asks (fingerprint
`SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU`, from api.github.com/meta):

```bash
KEY=/etc/telemetry/deploy_key     # Windows: /c/ProgramData/telemetry/secrets/deploy_key
DIR=/opt/telemetry                # Windows: /c/telemetry
KH="$(mktemp)"
echo 'github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl' > "$KH"
sudo env GIT_SSH_COMMAND="ssh -F /dev/null -i $KEY -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o GlobalKnownHostsFile=/dev/null -o UserKnownHostsFile=$KH" \
    git clone -q git@github.com:maloriedelilah/system-telemetry.git "$DIR"
cd "$DIR" && sudo ./update.sh && sudo ./install.sh; rm -f "$KH"
```

On Windows the secrets folder is locked to SYSTEM and Administrators **before** the key is made,
so the key never inherits Users:RX.

(On Windows, drop the `sudo`. Or skip Git Bash: from cmd, PowerShell or a double-click, run
`update.cmd` and `install.cmd`, which find Git Bash in Program Files, ask for Administrator rights,
and pass their arguments through, e.g. `install.cmd --ring canary`.) `update.sh` checks out the newest release tag, and
`install.sh` asks for the MQTT broker (or `none` for a Pane-only box), the optional Pane URL,
which collectors this box runs (NVIDIA / LHM / Arc GPUs) and the model-label source. It then
writes `.env`, builds the venv and registers the service: a **systemd timer** on Linux
(single-shot every 30 s), an **NSSM loop** on Windows, started as LocalSystem.

**Fleet mode (Linux, no questions).** Pane serves `telemetry-install.sh`, which does all of the
above with one line that `add-box.sh` prints. Under the hood it runs:

```bash
sudo ./install.sh --profile host|gpu|vm --pane-url http://<pane>:8427 --run-user telemetry --token-stdin [--sites]
```

`host` is CPU/RAM/disk and `vm` is for VMs. GPUs and their loaded models are found on their own
on any profile (see Loaded-model labels), so `gpu` and `--models` are no longer needed; both are
still accepted. MQTT is off in every profile.
The profile rewrites `.env` each time, so rerunning the same line puts a drifted box back on
the standard. `--token-stdin` reads the Pane token on stdin and saves it 0400 for the run user.
Missing `git`, `python3-venv` or `python3-pip` are installed first. `--sites` turns on the
public-site probes (pane only; see Site probes below) and `--no-sites` turns them off; with
neither, a rerun or `--reconfigure` keeps whatever `.env` already says. Fleet mode needs the install dir to be
root's, as update.sh does.

Re-run to reconfigure:

```bash
cd /opt/telemetry   # or  cd /c/telemetry
sudo ./install.sh --reconfigure
```

## Update

```bash
cd /opt/telemetry   # or  cd /c/telemetry (elevated Git Bash), or on Windows: C:\telemetry\update.cmd
sudo ./update.sh                     # the newest vX.Y.Z tag
sudo ./update.sh v1.4.0              # or a specific one (not older than the installed one)
sudo ./update.sh --rollback v1.4.0   # back to an older one, on purpose
```

It fetches the tag with the box's deploy key, checks it out, then re-runs as the new
`update.sh` to refresh deps and restart the service. It refuses an install with local changes
to tracked files (nothing is changed). `.env`, `venv/`, `secrets/` and `logs/` are git-ignored,
so an update never touches them.

**A `vX.Y.Z` tag is code each box runs as root** at its next update (the checkout, then pip
and the restart), so these guard it, all checked by the box's current `update.sh` before
anything is checked out:

- `update.sh` installs a tag only if its commit is on main (which takes only reviewed,
  CI-green PRs).
- **Signed releases (OPS-75).** When the box has a trusted signers file
  (`/etc/telemetry/allowed_signers`, or `C:\ProgramData\telemetry\secrets\allowed_signers`, root's
  or Administrators' only), a tag must carry an SSH signature by a key in it. Unsigned,
  lightweight or GPG-signed tags are refused. The `allowed_signers` in the checkout is never
  what judges a tag: the box's own copy is. Without the file a manual run warns and goes on,
  but only until the box's first verified install; after that a missing file is a refusal,
  manual runs and `--rollback` included. An unattended run (`--auto`) always refuses without
  it. On Windows the secrets folder must grant only SYSTEM and Administrators.
- A tag that has moved since the box first saw it is refused (first sights are kept in
  `/var/lib/telemetry-update/tags`, or `C:\ProgramData\telemetry\secrets\state\tags`).
- An older tag than the installed one is refused unless `--rollback` names it, so a tag
  deleted on GitHub never walks a box backwards.
- On GitHub, Settings → Rules → Rulesets, a tag ruleset on `v*` restricts creations,
  updates and deletions to the repo admin.

If an update stops after the checkout (pip or the restart failed), fix the cause and run
`./update.sh` again: it records each finished update, so it finishes instead of saying
"already there". A conversion that fails before its checkout removes the `.git` it started,
and one interrupted midway is resumed.

**A box installed from the old release tarball** (no `.git`; slimridge, Eighty-Eight,
SilverPancake) converts itself on its first run of the new `update.sh`. Make its deploy key
(steps 1 and 2), copy the new `update.sh` into the install dir once (scp it from a
workstation), and run it. Files that differ from the release are copied to `.pre-update-<time>/` and listed, then
replaced; `.env`, the venv, `secrets/` and the logs are kept.

## Cut a release (maintainer)

One command, from any clone of the repo, with `gh` authed (and `gh auth setup-git`, so git
can push the tag) and your SSH signing key set up once:

```bash
git config --global gpg.format ssh
git config --global user.signingkey ~/.ssh/id_ed25519.pub   # a key listed in allowed_signers
```

Then:

```bash
./release.sh          # next patch  (v1.4.0 -> v1.4.1)
./release.sh minor    #             (v1.4.0 -> v1.5.0)
./release.sh v1.6.0   # a specific version, newer than the newest
```

It tags main's current commit `vX.Y.Z` with an annotated tag signed by your SSH key, checks
the signature against main's `allowed_signers` (a key boxes wouldn't accept is refused before
anything is pushed), pushes the tag, then publishes the release with notes listing the merged
PRs. The tag is the version: nothing in the code is bumped, so nothing is
committed or pushed (main takes changes only through PRs). It releases GitHub's main as it
is (not your clone's files), only once main's CI has passed on that commit, and refuses if
main hasn't changed since the last release. Boxes pick up the newest tag with `./update.sh`.

**`allowed_signers`** lists the keys whose tags boxes install: Malorie's for now, Prime's
later. It's changed by PR like any code, and reaches a box's trusted copy only through
`./install.sh` (run by hand) or a release signed by a key the box already trusts.

### Unattended updates (OPS-75)

`autoupdate.sh` is the box's self-updater. install.sh copies it outside the checkout
(`/usr/local/sbin/telemetry-autoupdate`, or `C:\ProgramData\telemetry\secrets\bin\`) with the
trusted `allowed_signers`, and a timer (`telemetry-autoupdate.timer`) or a SYSTEM scheduled task
(`system-telemetry-autoupdate`) runs it about hourly, and once soon after boot: the timer 2–7 minutes in, at a
minute fixed per box; on Windows a second SYSTEM task (`system-telemetry-autoupdate-boot`), 2 minutes after startup.
So a box back from a reboot refreshes its `telemetry-update` heartbeat within minutes (OPS-185); a run lock left by
a run the reboot killed is taken over at once. Each finish also refreshes the installed timer from the release
(Linux, only one systemd accepts), so a timer change reaches the fleet with the release. Set a box's ring with `--ring` on install.sh
(either mode); a rerun without it keeps the ring `.env` already has. Living outside the checkout means a broken release can't
break the thing that rolls it back. Each finish puts the new release's copy there (only where one is installed,
only if it parses, by rename), so the updater moves with the fleet. Each run:

1. reads the ring from `.env`: `TELEMETRY_UPDATE_RING=canary|main|off` (default `main`);
2. reads main's tip: an `AUTOUPDATE_PAUSED` file there stops every box, canaries too;
3. reads Pane's fleet settings (below): `paused` stops every box, and `skip` passes tags over;
4. picks the newest release above the installed one that isn't skipped or on the box's bad list;
5. main ring: the newest release the box first saw 24 h ago or more, whatever is newer (so frequent releases
   can't hold it back); canary: the newest, at once;
6. runs telemetry once as a baseline (an unhealthy box isn't updated);
7. runs `update.sh --auto <tag>`, so every signature, moved-tag and on-main check applies;
8. checks the new run: it succeeds, prints `telemetry <tag>`, and pushes no fewer lines than the
   baseline (after the version line), with one retry a minute later. Lines a release leaves out on purpose
   don't count against it (OPS-174): telemetry logs them per reason after its push line
   (`; left out on purpose: vdisk=1 wsl=0`), and the check compares `pushed + (left out now − left out
   before)` with the baseline. Only reasons in the updater's `KNOWN_SKIPS` count (a test keeps it equal to
   telemetry's `LEFT_OUT_REASONS`), and a release declaring more than half the baseline as newly left out
   is rolled back as suspect. On Windows the check is one telemetry cycle run in the foreground
   (`python -m telemetry --once`) as SYSTEM, not the service's log;
9. if not, checks the previous tag back out and runs *that* release's own finish, and skips the bad
   tag until a newer one appears;
10. writes the `telemetry-update` heartbeat, which Pane shows with the others: not ok after a
   failure or rollback, and late when the updater stops running.

**Pane's fleet settings** (OPS-158) are live: changing them needs no PR, release or deploy. Pane serves them
from its admin site, and every box with `PANE_URL` set reads
`https://pane.soyarma.net/fleet/updates.json` (a name for pane's tailnet address, OPS-165):

```json
{"paused": false, "skip": ["v1.12.2"]}
```

The file can only hold back updates, never pick one: every release still has to pass the signature,
moved-tag and on-main checks. A file that isn't exactly that shape (unknown or repeated keys, a
`paused` that isn't true or false, more than 64 tags, a tag that isn't `vX.Y.Z`) is refused and said
in the log, and the run carries on by age. So does a run that can't reach Pane, so a Pane outage never
freezes the fleet. `TELEMETRY_FLEET_SETTINGS_URL` overrides the address; set but empty, the box
doesn't read Pane at all. `PROMOTED` on main is no longer read.

**Turning it on, once per box** (the release that adds the updater, then the installer, by hand):

```bash
sudo ./update.sh && sudo ./install.sh --ring canary   # slimridge (Linux canary)
sudo ./update.sh && sudo ./install.sh                 # every other Linux box (main ring)
./update.sh && ./install.sh --ring canary             # Eighty-Eight, from an elevated Git Bash
```

On Windows install.sh also turns on NSSM log rotation (10 MB), and the hourly task keeps the five
newest rotated logs. A rerun of install.sh keeps the service's run user unless `--run-user` says
otherwise.

## Layout

```
telemetry/          the package
  config.py         env/.env + shared helpers
  nvidia.py         nvidia-smi GPUs + loaded-model labels
  lhm.py            LibreHardwareMonitor reader + host/GPU adapter
  mqtt.py           HA discovery + state publishing
  pane.py           Influx line protocol + push to Pane
  sites.py          public-site health probes (pane only)
  heartbeats.py     status files from occasional jobs -> live heartbeats (HEARTBEATS_DIR)
  postgres.py       this box's Postgres -> db_* readings (TELEMETRY_POSTGRES=1)
  storage.py        read-only filesystems and disk error counts (Linux)
  inbox.py          site inboxes: heartbeats and security events apps hand over (Linux)
  __main__.py       orchestrator (python -m telemetry)
install.sh          interactive installer (prompts -> .env, venv, service)
update.sh           move to the newest signed release tag (deploy key) + deps + restart
release.sh          maintainer: sign and push the tag vX.Y.Z on main, publish the release
allowed_signers     the keys whose release tags boxes install (OPS-75)
requirements.lock   exact pins + sha256 of every file; what finish installs (tools/lock.py writes it)
autoupdate.sh       the unattended updater: rings, Pane's fleet settings, health check, rollback (OPS-75, OPS-158)
inbox-root.sh       makes or puts back the site-inbox drop folder (install + every update, OPS-154)
sites.txt           the public sites pane probes (TELEMETRY_SITES=1)
.env.example        config schema reference (the installer writes the real .env)
service/            systemd unit/timer + NSSM reference
```

## Roles (per-machine, set during install)

Each box sets what it runs. The collectors are independent flags:

| variable | default | meaning |
|----------|---------|---------|
| `TELEMETRY_NVIDIA` | `auto` | GPUs from `nvidia-smi` whenever it's installed: nothing to set on a GPU box. `off` turns them off; `1` also complains when `nvidia-smi` is missing. The `0` older installs wrote reads as `auto`, except with `LHM_GPUS=1`, where `0` still means off (so a card isn't counted twice). |
| `TELEMETRY_LHM` | `0` | LibreHardwareMonitor (Windows host temps) |
| `LHM_GPUS` | `0` | GPUs from LHM too (an Arc card has no `nvidia-smi`) |
| `TELEMETRY_HOST` | `0` | Linux CPU/RAM/disk (psutil, hwmon) |

| machine       | LHM | LHM_GPUS | notes |
|---------------|:---:|:--------:|-------|
| Chonky        |  0* |    0     | RTX 3090; LHM optional for host temps |
| Eighty-Eight  |  1  |    0     | dual Xeon + 3×V100 + K2200; LHM = host temps only |
| SilverPancake |  1  |    1     | Arc B580 has no nvidia-smi; LHM supplies the GPU |

`*` flip to 1 whenever you want Chonky's CPU/RAM/disk temps too.

## Loaded-model labels

Found on their own; there is nothing to configure. Each cycle `nvidia-smi` lists the processes
on every card, and each is named:

| on the card | label |
|-------------|-------|
| llama.cpp `llama-server` (bare metal, NSSM or Docker) | its `--alias`, else its model file (`-m`, without `.gguf`), else `-hf` repo |
| Ollama | the models its local API (`/api/ps`) has loaded |
| vLLM, or anything started with `--model` / `--model-path` | that model |
| ComfyUI | `busy: ComfyUI` |
| anything else | `busy: <process>` (`busy: python train.py`): the program name only, never its options |
| nothing | `idle` |
| memory in use but no process listed (WSL; another Windows session) | `busy: process not visible` |
| a lookup that failed | `unknown: <why>`, with the reason on stderr |

Every card gets a label, so the dashboard has a row per card and never a silent gap. A model
spread over several cards shows on each of them. Ollama doesn't say which card holds which model,
so every card running Ollama shows its whole list. Ollama is asked at `http://127.0.0.1:11434`;
set `MODEL_SOURCE=ollama` and `MODEL_API_URL` only if it listens somewhere else.

Labels never carry a process's options: vLLM's model is the first word after `serve` that isn't an
option, a model URL loses its query string and credentials, and a process that rewrote its title into
one string is split back into words first. The Ollama lookup has an overall 5 s deadline and a 256 KiB cap.

`MODEL_FILTER` (comma-separated substrings) keeps only matching model names. `MODEL_SOURCE=off`
turns labels off, and `MODEL_SOURCE=lmstudio` keeps the LM Studio API adapter (`MODEL_API_URL`,
`MODEL_API_PATH`). The older sources `none`, `docker`, `llamaserver` and `ollama` all mean auto now.

## Pane

Pane is the fleet's VictoriaMetrics backplane on the tailnet. With `PANE_URL` set,
every cycle pushes the data it just collected to Pane **in addition to** MQTT (the
two outputs are independent: if one is down the other still goes out, and the exit
status is non-zero if either failed).

Each box has its own bearer token. Pane's vmauth stamps `host=<box>` on whatever
that token writes and accepts only `POST /influx/write` (Influx line protocol) and
`/api/v1/import/prometheus`, so a box can't write as another.

| variable | meaning |
|----------|---------|
| `PANE_URL` | Pane's vmauth base URL, e.g. `http://100.92.61.42:8427`. Empty = Pane off. |
| `PANE_TOKEN_FILE` | file holding this box's token. Default `/opt/telemetry/secrets/pane_token` (Linux), `C:\ProgramData\telemetry\secrets\pane_token` (Windows). |
| `PANE_TIMEOUT` | seconds to wait on Pane per network operation (default 10). |

A box that only reports to Pane (a Linode, say) sets `MQTT_HOST=` (present but
empty) and no MQTT user/password; MQTT is then skipped. Leaving `MQTT_HOST` out of
`.env` entirely keeps the old default broker.

### Putting the token on a box

The token is never an environment variable, never in `.env`, never on a command
line and never logged; it is read from the file every cycle, so rotating it needs
no restart. Get one by running `add-box.sh <box-name>` on pane, then on the box:

The easy way is the installer: rerun your fleet-mode command with `--token-stdin`
and paste the token (or use Pane's one-line installer, which asks for it).

By hand: install.sh makes `/opt/telemetry/secrets` root's (0750, group = the service
user's group). The service user can read its token there but can't add, replace or
link anything, so a rerun of the installer never writes through something it planted.
Write the file as root, then hand it over:

```bash
# <service-user> is the account the systemd unit runs as (see User= in the unit).
sudo sh -c 'umask 077; cat > /opt/telemetry/secrets/pane_token'
#   paste the token, Enter, Ctrl-D
sudo chown <service-user> /opt/telemetry/secrets/pane_token
sudo chmod 0400 /opt/telemetry/secrets/pane_token
ls -l /opt/telemetry/secrets/pane_token     # -r-------- <service-user>
```

If the file is readable by group or other, each run prints a warning (and carries
on). If the install dir isn't `/opt/telemetry`, set `PANE_TOKEN_FILE` in `.env`.

On Windows the service runs as LocalSystem. Put the token in
`C:\ProgramData\telemetry\secrets\pane_token` and restrict the folder from an
elevated prompt:

```
icacls C:\ProgramData\telemetry\secrets /inheritance:r /grant:r "SYSTEM:(OI)(CI)F" "Administrators:(OI)(CI)F"
```

From the release with the self-updater (OPS-75), install.sh does this itself: it locks
`secrets\` (and the install dir, which SYSTEM runs) to SYSTEM and Administrators, with
Administrators as owner, and stops if icacls fails.

### What is sent

Influx line protocol, one POST per cycle to `{PANE_URL}/influx/write`, with no
timestamps and no host tag (Pane adds both). VictoriaMetrics names each series
`<measurement>_<field>`; the names are fixed by Pane's fleet dashboard:

| line | fields |
|------|--------|
| `gpu,gpu=<index>,name=<gpu name>` | `temp_c util_percent mem_used_mb mem_total_mb mem_pct power_w` |
| `gpu_model,gpu=<index>,model=<label>` | `loaded=1` |
| `cpu,cpu=<name>` | `temp_c load_percent power_w` |
| `mem` | `used_gb total_gb used_percent` |
| `disk,disk=<name>` | `temp_c used_percent` |
| `security_event,site=<folder>,kind=<k>`, `inbox,site=<s>` and `inbox_root` | `count`; `waiting refused folder_ok owner`; `ok sites strays over_cap relearned shared_owner` (site inboxes, OPS-154) |
| `telemetry_version,version=<tag>,ring=<canary/main/off>` | `num` (the release as one number, v1.10.1 = 11001; `unknown` and 0 without a VERSION file; OPS-144, for Pane's Telemetry page) |
| `fs,mount=<path>` | `readonly errors` (Linux host stats; `errors` on ext4 only; see "Storage health") |
| `blockdev,device=<sdX>` | `io_errors` (Linux SCSI/SATA disks only; virtual disks send none unless `TELEMETRY_BLOCKDEV=all`) |
| `telemetry` | `up=1 gpus=<n>` (heartbeat every cycle, even with no GPU) |
| `site,site=<label>,check=<health\|up>` | `up reachable code latency_ms db_ok cert_days` (TELEMETRY_SITES=1; `site_up` is what Pane's Sites page reads) |
| `site_probe` | `sites healthy control_ok` (TELEMETRY_SITES=1) |
| `heartbeat,check=<name>` | `ok age_s period_s` (HEARTBEATS_DIR status files) |
| `db,cluster=<name>` | `up in_recovery connections connections_max queries_per_s replication_lag_s streaming replicas_streaming disk_used_percent data_readonly mem_used_percent cpu_percent` (TELEMETRY_POSTGRES=1; Pane's Databases page) |
| `db_slot,cluster=<name>,slot=<slot>` | `active retained_bytes wal_status` (TELEMETRY_POSTGRES=1, the primary's replication slots; `wal_status` 0 reserved, 1 extended, 2 unreserved, 3 lost) |
| `llm,server=<name>` | `up readable prompt_tokens_total prompt_seconds_total tokens_predicted_total tokens_predicted_seconds_total requests_processing requests_deferred n_tokens_max n_decode_total n_busy_slots_per_decode` (LLAMA_METRICS; see "llama-server") |
| `telemetry_sends,kind=<kind>` | `listed=1`, one per kind of reading this box is set up to send |

`telemetry_sends` lists the kinds of reading this box is set up to send: `telemetry` always, `gpu`
with the nvidia or LHM reader on, `cpu`, `mem` and `disk` with host stats on, `fs` with host
stats on Linux, `db` with Postgres readings on, `llm` with LLAMA_METRICS set, `site` with site probes on, and `heartbeat` when `HEARTBEATS_DIR` is set (even if that folder is missing, which then
shows as a gap) or the self-updater's folder exists. A kind is the first word of a series
name. The list comes from the configuration, never from what was read in that cycle, so a card or
disk that drops out still shows as a gap on Pane. A kind that is switched off stops counting as a
gap at the next push.

Readings that are missing or not finite are left out. The GPU memory percentage is
`mem_pct`, not `mem_used_*`, on purpose: the dashboard takes the max of every series
matching `.*gpu.*mem.*used.*`, so only `gpu_mem_used_mb` may match.

### Site probes (pane only)

With `TELEMETRY_SITES=1`, each 30 s cycle also GETs every URL in `sites.txt`, in parallel, and
sends one `site,site=<label>,check=<health|up>` line per site:

- `reachable`: any HTTP answer came back (0 means DNS, refused, timeout or a bad certificate)
- `code`, `latency_ms`, and `cert_days` (days until the TLS certificate expires)
- `up` (so `site_up`, the name Pane's pages read): for a `health` line (the default), 200 + a JSON object whose `status` is `ok`
  (or `ok` is `true`) and whose `db`, if present, is `ok`; for an `up` line (a site with no
  health endpoint yet), any 2xx. The `check` tag tells the two apart on a dashboard.
- `db_ok`: from the `db` key, left out when there isn't one

The limits:
- **Where it can go:** https only, to public addresses only. Names are resolved first, and
  private, loopback, link-local and tailnet addresses are never connected to.
- **What it does on arrival:** no redirects, no proxy, at most 64 KiB read.
- **How long it can take:** `SITES_TIMEOUT` (8 s) bounds each socket operation, and
  `SITES_DEADLINE` (15 s) bounds the whole round. A probe still going at the deadline is
  reported as a timeout and abandoned. That needs the oneshot timer, so the probes refuse to run
  in loop mode. The unit also has `TimeoutStartSec=60`.
- **Where the list lives:** the list and the control URL (`https://www.google.com/generate_204`)
  are fixed in the repo, not settable from `.env`. To add or remove a site, change `sites.txt`
  in a PR; it reaches pane with the next release. Two lines with the same label are refused.

When the control URL fails too (`site_probe control_ok` 0), pane has lost the internet and
the sites may be fine, so alert rules should hold their fire. An unhealthy site prints one line
on stderr per cycle; it does not fail the cycle.

### Heartbeat files (jobs that run now and then)

A job that runs once a day can't keep a series alive on Pane by itself: the pages look back a
few minutes. So the job writes a status file when it finishes, and every telemetry cycle turns
each entry into `heartbeat,check=<name> ok=..,age_s=..,period_s=..` with the age computed now.
Those are the names Pane's Heartbeats panels read. The age keeps growing between runs, so a
backup that stops being made shows as it passes its period.

Set `HEARTBEATS_DIR` to the folder (Chonky: `C:\scripts\status`). Each `*.json` in it:

```json
{"version": 1, "checks": [
  {"check": "backup:dbserver daily/app", "last_ok": 1794552000, "period_s": 93600, "ok": true}
]}
```

- `last_ok` is in Unix seconds, and `period_s` is how old it may get.
- `ok: false` means the job itself failed.
- `ok` on Pane is 1 only if the file says ok and the age is within the period.
- Bad files and entries are reported by name and number, never by their text, and skipped.
- Limits: 64 files of 64 KiB each, and 500 checks in all.

### Site inboxes (Linux, OPS-154)

One Pane token per box, held by telemetry: the sites on a box hold none. Sites hand their heartbeats
and security events to telemetry by writing files into a folder of their own under one drop folder,
`/var/lib/telemetry/inbox/`, with pane's vendored `pane_inbox.py`; telemetry sends them with the box's
token every cycle, labelled by the folder's name, so a site can never speak as another.

Nothing is set up per site, and a site never waits on monitoring. install.sh makes the drop folder,
and update.sh's finish puts it back on every release (`inbox-root.sh`), so there's no option to give.
A site's `pane_inbox.py` makes its own `<site>/` folder the first time it writes, and telemetry finds it.
If telemetry isn't there or the folder can't be made, the site carries on and its writes are dropped.

- **The drop folder** is root's, with telemetry's group, mode 3753: any site can make its own folder in
  it but can't list it, nobody can rename or remove another's entry, and a new folder gets telemetry's
  group so telemetry can read it. A drop folder Docker made first (root:root 0755) is put right.
- **A site's folder** is `<site>/` (lowercase letters, digits and dashes, up to 32), owned by the site's
  uid with telemetry's group, mode 2770. Bind-mount the drop folder, read-write, into the site's
  container. Never add telemetry's group to a container: an owner in it is refused and shows red.
- **Who owns which folder:** the first owner seen is pinned in `/var/lib/telemetry/state/inbox-owners.json`;
  a folder whose owner changes is refused. Owners pinned again because the state was lost go amber
  (`relearned`), as does one uid owning two folders (`shared_owner`). If `/opt/<site>/platform.json` has
  `inbox.uid`, it's a cross-check of the owner, never a requirement. At most 64 site folders a cycle, 16
  new owners pinned a cycle, and 256 pinned in all; the rest wait and are counted (`over_cap`). Anything
  in the drop folder that isn't a site folder is skipped and counted (`strays`).
- **What a site may write:** `heartbeat-<component>.json` (one check, `<site>-<component>`, in the
  heartbeat-file format; its age comes from `last_ok`, so a stopped site goes late and missed) and
  `<kind>.<id>.evt` (a count, 1 to 1,000,000, never rewritten; any kind of lowercase letters, digits and
  underscores). Writers rename a dot-prefixed temp file into place. Anything else is refused, counted and
  left alone.
- **How it's read:** each folder is opened without following links and each file relative to it; a file
  counts only if it's a regular file with one link, owned by the folder's owner, under the size cap.
  Event files are deleted only after Pane has taken the push, and only if they're still the file that
  was read. At most 500 event files per site a cycle; the rest wait. Each cycle sends
  `inbox,site=<s> waiting=<n>,refused=<n>,folder_ok=<1|0>,owner=<uid>` per site and one
  `inbox_root ok,sites,strays,over_cap,relearned,shared_owner` line, so Pane sees a backlog, a folder it
  can't trust, and a drop folder that's missing or changed.

### Storage health (Linux, OPS-127)

On Nov 27 dbserver-2's SSD hung, root went read-only, and Postgres went down, yet this agent ran on
from memory and sent normal-looking readings the whole time. So every Linux box with host stats now
also sends, from `/proc` and `/sys` only (nothing touches the disks, so a hung disk can't hang it):

- **`fs_readonly{mount}`**, 1 when a real filesystem is mounted read-only. "Real" means on a block
  device or ZFS. Loop devices, snaps' squashfs, ISO images, tmpfs, overlay and network mounts are
  skipped. The mount table is init's (`/proc/1/mounts`), so a service's own sandboxed view never
  counts. Under WSL, its own system images (the kernel headers and modules, `/mnt/wsl*`,
  `/usr/lib/wsl`) are skipped too: WSL mounts them read-only from real `/dev` disks (OPS-152).
- **`fs_errors{mount}`**, ext4's own error count for that filesystem (`/sys/fs/ext4/<dev>/errors_count`,
  kept in the superblock across reboots). Not sent for other filesystems.
- **`blockdev_io_errors{device}`**, the failed-command count of each SCSI/SATA disk since boot
  (`/sys/block/<dev>/device/ioerr_cnt`). NVMe disks have no such counter, so they send none.
  Virtual disks send none either (a Linode's QEMU disk, Hyper-V's and WSL's Msft ones, VMware,
  VirtualBox), found from the disk's vendor and model: smartd's routine polling fails against them,
  so the count climbs with nothing wrong, and their real failures belong to the host (OPS-152).
  `TELEMETRY_BLOCKDEV=all` in `.env` sends them anyway, and `none` sends no disk; the default is `auto`.

Pane treats a read-only mount as a failure, and any rise in `fs_errors` within the hour as one too.
`blockdev_io_errors` fails only on a burst of 20 or more in an hour: smartd polls every 30 minutes,
and most disks reject a couple of its commands each time, so a healthy disk's count rises about 4
an hour (OPS-151). No setup: these come with the release.

### Postgres (dbserver and dbserver-2)

With `TELEMETRY_POSTGRES=1` in `.env`, each cycle asks this box's Postgres one read-only question over the
local socket and sends the `db` and `db_slot` lines above (OPS-61, OPS-127). When Postgres doesn't answer,
`db_up=0` still goes out with the disk numbers, so Pane shows it down rather than quiet. `data_readonly=1`
means the data directory's filesystem went read-only, which is how dbserver-2 failed on Nov 27.
`TELEMETRY_PG_CLUSTER` names the series (default: the hostname).

It connects as the role `telemetry`, which holds only `pg_read_all_settings` (for the data directory)
and `pg_read_all_stats` (for replication and the connection count). `pg_read_all_stats` also lets the role
see other sessions' full query text in `pg_stat_activity`. The collector only counts rows and never reads
it, but a role that can see replication lag can't avoid that. There's no password: Postgres lets this
box's run user in as `telemetry` over the socket by peer authentication with an ident map. Set it up once
per box, one step at a time. Postgres 18 on Ubuntu keeps these files in `/etc/postgresql/18/main/`.

1. **The role** (on the primary only; a physical standby gets it through replication):
   `sudo -u postgres psql -c "CREATE ROLE telemetry LOGIN; GRANT pg_read_all_settings, pg_read_all_stats TO telemetry;"`
2. **The ident map:** add `telemetry  <run user>  telemetry` to `pg_ident.conf`. The run user is the
   `User=` in `/etc/systemd/system/system-telemetry.service`.
3. **The pg_hba line:** add `local  postgres  telemetry  peer map=telemetry` to `pg_hba.conf`, **above** the
   other `local` lines, since the first match wins.
4. `sudo systemctl reload postgresql`, then set `TELEMETRY_POSTGRES=1` in this checkout's `.env`.

Check: `psql -X -h /var/run/postgresql -U telemetry -d postgres -c "select pg_is_in_recovery()"`, run as
the run user, answers without asking for a password. Within a minute, Pane's Databases page shows the box.

The query rate is measured inside each run: the transaction count is read, then read again 2 s later, so
nothing is kept between cycles.

### llama-server (redorigin, OPS-197)

With `LLAMA_METRICS` in `.env`, each cycle reads each listed llama-server's Prometheus `/metrics` and sends
the `llm` line above. The servers must run with `--metrics`. Pane turns the counters into tokens per second
(the increase in tokens over the increase in seconds), so the rate is a true average over the window, not
llama-server's own since-start figure.

- **The list:** `name=http://127.0.0.1:PORT`, comma-separated. Set it in fleet mode with
  `install.sh --profile gpu ... --llama-metrics sally=http://127.0.0.1:1234,chandra=http://127.0.0.1:1235`.
  A rerun without the option (the self-updater's included) keeps it; `--no-llama-metrics` clears it.
  Only plain http on `127.0.0.1` or `[::1]` is accepted, never `localhost` (a hosts file could point it
  elsewhere) or another address. That keeps each key on this box.
- **Each server's key** (its `--api-key`), once per server, as root: `sudo ./llama-key.sh sally`. It asks
  at a hidden prompt (or reads one line with `--stdin`) and saves `secrets/llama_sally.key`, 0400, owned by
  the run user, the same way install.sh keeps the Pane token. `--remove` deletes it. A server with no
  `--api-key` needs no key file.
- **How the key is used:** read each cycle and sent only as a bearer token to that server's own address,
  with no proxy, and with redirects refused (a redirect would resend it). It never appears in a report:
  a bad key file says "contents not shown".
- **What Pane sees:** `llm_up` is 0 when the server doesn't answer. `llm_readable` is 0 when it answered
  but refused the key (401/403, with a report naming the key file) or sent something unusable, so a wrong
  key shows as yellow, not as a server that's down.

### Checking it is arriving

Open the fleet dashboard on Pane: the box should appear within a cycle or two, and
`telemetry_up` should be 1. On the box, a good cycle prints
`Pane: pushed <N> lines for <box> (204)`. On Linux that's in `/run/system-telemetry.last-run`, which
holds only the latest run; on Windows, `logs/telemetry.out.log`. Failures print a block like

```
!!! Pane rejected the push
    Did:      POST http://100.92.61.42:8427/influx/write (<N> lines)
    Expected: 204
    Got:      401 ...
    Next:     the token is wrong or not added on Pane ...
```

on stderr (`telemetry.err.log` on Windows). Redirects are never followed, since that
would resend the token to wherever they point.

On Linux, failures go to the journal (`journalctl -u system-telemetry`) as warnings, and a routine
run writes nothing there. A run every 30 s used to add about five journal lines, which journald
turned into roughly 7 GB a day of disk writes (frigate, Dec 16, OPS-189). The unit keeps them out:
stdout goes to the file in `/run` (RAM), stderr to the journal at warning, and `LogLevelMax=warning`
drops systemd's own Starting/Finished lines for each run. The self-updater's health check reads the
file, and keeps the unit in step with the installed release's `service/telemetry.service`.

## Notes

- **`.env` is gitignored** — it holds `MQTT_PASS` (but never the Pane token, which
  lives in its own file). Never commit it. The installer
  writes it with `umask 077` (owner-readable only).
- **Single- vs dual-socket** is automatic: socket 0 keeps bare `cpu_*` entities
  (no churn), extra sockets become `cpu1_*`, `cpu2_*`.
- **HA discovery prefix is `homeassistant`** (the default) even though the HA
  instance is named cooperhome.
- **Windows service runs as LocalSystem** — the venv bundles its own deps, and
  the LHM (`localhost:8085`) and LM Studio (`localhost:1234`) endpoints are
  reachable from any account, so no run-as-user step is needed. Bonus: it
  survives Windows password changes.
- LHM `/vram` is Windows commit charge, not GPU VRAM; the reader keys RAM off
  `/ram` and GPU VRAM off `/gpu-*`.
