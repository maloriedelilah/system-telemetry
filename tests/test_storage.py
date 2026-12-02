"""Storage health (OPS-127): read-only filesystems and disk error counters from a faked /proc and /sys,
and their Pane lines.

Standalone script; the exit status is the verdict (CI runs every tests/test_*.py).
Run from the repo root:  python tests/test_storage.py
"""
import importlib, os, sys, tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from telemetry import config, pane, storage  # noqa: E402

main = importlib.import_module("telemetry.__main__")   # importing it starts nothing

FAILS, COUNT = [], [0]
TMP = tempfile.mkdtemp(prefix="storage-test-")
SYS = os.path.join(TMP, "sys")


def check(name, cond, got=None):
    COUNT[0] += 1
    if cond:
        print("ok  " + name)
    else:
        FAILS.append(name)
        print("FAIL " + name + ("" if got is None else "\n     got: %r" % (got,)))


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    return path


# The device nodes don't exist here, so resolving is faked: /dev/mapper names map to dm-N as on a real box.
LINKS = {"/dev/mapper/vg-root": "/dev/dm-0", "/dev/mapper/vg-pgdata": "/dev/dm-1"}


def resolve(p):
    return LINKS.get(p, p)


TABLE = write(os.path.join(TMP, "mounts"), "\n".join([
    "sysfs /sys sysfs rw,nosuid,nodev,noexec,relatime 0 0",
    "proc /proc proc rw,nosuid,nodev,noexec,relatime 0 0",
    "/dev/mapper/vg-root / ext4 rw,relatime 0 0",
    "tmpfs /run tmpfs rw,nosuid,nodev,size=1632924k,mode=755 0 0",
    "/dev/nvme0n1p1 /boot/efi vfat rw,relatime,fmask=0077,dmask=0077 0 0",
    "/dev/loop3 /snap/core22/1722 squashfs ro,nodev,relatime,errors=continue 0 0",
    "/dev/loop9 /mnt/image ext4 ro,relatime 0 0",
    "/dev/sr0 /media/cdrom iso9660 ro,nosuid,nodev 0 0",
    "overlay /var/lib/docker/overlay2/abc/merged overlay rw,relatime,lowerdir=/x 0 0",
    "/dev/mapper/vg-pgdata /var/lib/postgresql ext4 rw,relatime 0 0",
    "/dev/sdb1 /srv/my\\040photos xfs rw,relatime 0 0",
    "tank/data /tank/data zfs rw,xattr,noacl 0 0",
    "nas:/export /mnt/nas nfs4 rw,relatime 0 0",
    "short line",
]) + "\n")
write(os.path.join(SYS, "fs/ext4/dm-0/errors_count"), "0\n")
write(os.path.join(SYS, "fs/ext4/dm-1/errors_count"), "3\n")

m = storage.mounts(TABLE, SYS, resolve)
by = {x["mount"]: x for x in m}
check("only real filesystems, in table order",
      [x["mount"] for x in m] == ["/", "/boot/efi", "/var/lib/postgresql", "/srv/my photos", "/tank/data"], m)
check("root is read-write with no ext4 errors", by["/"] == {"mount": "/", "readonly": 0, "errors": 0}, by.get("/"))
check("ext4 errors read through the dm name", by["/var/lib/postgresql"]["errors"] == 3, by.get("/var/lib/postgresql"))
check("errors only for ext4 (vfat, xfs, zfs send none)",
      by["/boot/efi"]["errors"] is None and by["/srv/my photos"]["errors"] is None and by["/tank/data"]["errors"] is None, m)
check("a snap's squashfs is skipped (read-only by design)", "/snap/core22/1722" not in by, m)
check("a loop device is skipped even when ext4", "/mnt/image" not in by, m)
check("a CD's iso9660 is skipped", "/media/cdrom" not in by, m)
check("tmpfs, overlay, proc and NFS are skipped",
      not any(k in by for k in ("/run", "/var/lib/docker/overlay2/abc/merged", "/proc", "/mnt/nas")), m)
check("an octal-escaped path is decoded", "/srv/my photos" in by, m)

# Nov 27: the kernel remounted root read-only after errors.
ro = write(os.path.join(TMP, "mounts-ro"),
           "/dev/mapper/vg-root / ext4 ro,relatime 0 0\n/dev/mapper/vg-pgdata /var/lib/postgresql ext4 rw 0 0\n")
write(os.path.join(SYS, "fs/ext4/dm-0/errors_count"), "7\n")
m = storage.mounts(ro, SYS, resolve)
check("a read-only root reads readonly=1 with its error count", m[0] == {"mount": "/", "readonly": 1, "errors": 7}, m)
check("'ro' is matched as an option, not inside another one",
      storage.mounts(write(os.path.join(TMP, "m-errors"), "/dev/sda1 / ext4 rw,errors=remount-ro 0 0\n"),
                     SYS, resolve)[0]["readonly"] == 0)

dup = write(os.path.join(TMP, "mounts-dup"),
            "/dev/sda1 /data ext4 rw 0 0\n/dev/sda2 /other xfs rw 0 0\n/dev/sdc1 /data xfs ro 0 0\n")
m = storage.mounts(dup, SYS, resolve)
check("a later mount on the same point is what counts, listed where it now sits",
      m == [{"mount": "/other", "readonly": 0, "errors": None}, {"mount": "/data", "readonly": 1, "errors": None}], m)

check("falls back to the next table when the first can't be read",
      [x["mount"] for x in storage.mounts([os.path.join(TMP, "nope"), ro], SYS, resolve)] == ["/", "/var/lib/postgresql"])
check("no readable table gives no mounts, without raising", storage.mounts([os.path.join(TMP, "nope")], SYS, resolve) == [])
check("the defaults read init's table first", storage.MOUNT_TABLES[0] == "/proc/1/mounts")

many = write(os.path.join(TMP, "mounts-many"), "".join("/dev/sd%s1 /m%d ext4 rw 0 0\n" % (chr(97 + i % 26), i) for i in range(40)))
check("at most MAX_MOUNTS filesystems", len(storage.mounts(many, SYS, resolve)) == storage.MAX_MOUNTS)

# --- disks --------------------------------------------------------------------------------------
write(os.path.join(SYS, "block/sda/device/ioerr_cnt"), "0x1a\n")
write(os.path.join(SYS, "block/sdb/device/ioerr_cnt"), "0x0\n")
write(os.path.join(SYS, "block/sdc/device/ioerr_cnt"), "garbage\n")
os.makedirs(os.path.join(SYS, "block/nvme0n1/device"), exist_ok=True)       # NVMe: no counter
write(os.path.join(SYS, "block/loop0/device/ioerr_cnt"), "0x5\n")
write(os.path.join(SYS, "block/dm-0/device/ioerr_cnt"), "0x5\n")
d = storage.devices(SYS)
check("SCSI/SATA counters read as hex", d == [{"device": "sda", "io_errors": 26}, {"device": "sdb", "io_errors": 0}], d)
check("no /sys/block gives no disks", storage.devices(os.path.join(TMP, "nosys")) == [])

r = storage.read([os.path.join(TMP, "nope")], os.path.join(TMP, "nosys"), resolve)
check("read() on a bare box gives empty lists", r == {"mounts": [], "devices": []}, r)


def boom(*a, **k):
    raise RuntimeError("bug")


real = storage.mounts
storage.mounts = boom
try:
    r = storage.read(TABLE, SYS, resolve)
finally:
    storage.mounts = real
check("a bug reading mounts still returns the disks", r["mounts"] == [] and len(r["devices"]) == 2, r)

# --- Pane lines ---------------------------------------------------------------------------------
lines = pane.storage_lines({
    "mounts": [{"mount": "/", "readonly": 1, "errors": 7}, {"mount": "/srv/my photos", "readonly": 0, "errors": None}],
    "devices": [{"device": "sda", "io_errors": 26}]})
check("fs line with both fields", lines[0] == "fs,mount=/ readonly=1i,errors=7i" or lines[0] == "fs,mount=/ readonly=1,errors=7", lines)
check("fs line without errors leaves the field out, and escapes the space",
      lines[1].startswith("fs,mount=/srv/my\\ photos readonly=0") and "errors" not in lines[1], lines)
check("blockdev line", lines[2].startswith("blockdev,device=sda io_errors=26"), lines)
check("no reading, no lines", pane.storage_lines(None) == [] and pane.storage_lines({}) == [])

# --- declared kinds -----------------------------------------------------------------------------
saved = (config.TELEMETRY_HOST, config.IS_LINUX, config.TELEMETRY_LHM, config.TELEMETRY_NVIDIA)
try:
    config.TELEMETRY_HOST, config.IS_LINUX, config.TELEMETRY_LHM, config.TELEMETRY_NVIDIA = True, True, False, False
    k = main.sending_kinds([])
    check("a Linux host declares fs", "fs" in k, k)
    check("blockdev is never declared (NVMe-only boxes send none)", "blockdev" not in k, k)
    config.TELEMETRY_HOST = False
    check("no host readings, no fs", "fs" not in main.sending_kinds([]))
    config.TELEMETRY_HOST, config.IS_LINUX, config.TELEMETRY_LHM = True, False, True
    check("Windows (LHM) doesn't declare fs", "fs" not in main.sending_kinds([]))
finally:
    config.TELEMETRY_HOST, config.IS_LINUX, config.TELEMETRY_LHM, config.TELEMETRY_NVIDIA = saved

print("\n%d checks, %d failed" % (COUNT[0], len(FAILS)))
sys.exit(1 if FAILS else 0)
