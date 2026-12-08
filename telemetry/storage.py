#!/usr/bin/env python3
"""Linux storage health (OPS-127): read-only filesystems and disk errors.

On Nov 27 dbserver-2's SSD hung. Root went read-only and Postgres went down, but this agent ran on
from memory and sent ordinary-looking host readings the whole time, so nothing on Pane went quiet
and nothing said what was wrong. These readings are what was missing:

  fs,mount=<path>        readonly=0|1  errors=<n>
      one per real filesystem (a block device, or ZFS); errors is ext4's own error count
      (/sys/fs/ext4/<dev>/errors_count, kept in the superblock), sent only for ext4.
  blockdev,device=<sdX>  io_errors=<n>
      the SCSI/SATA layer's failed-command count (/sys/block/<dev>/device/ioerr_cnt, since boot),
      sent only for disks that have one. NVMe has no such file, so NVMe disks send none.
      Virtual disks (QEMU on a Linode or KVM, Msft on Hyper-V and WSL, VMware, VirtualBox, Google) send
      none either: smartd's routine polling fails against them, so the count climbs with nothing wrong,
      and a virtual disk's real failures belong to the host (OPS-152). TELEMETRY_BLOCKDEV=all sends
      them anyway, and none sends no disk at all; the default, auto, decides from the vendor and model.

The mount table is init's (/proc/1/mounts), falling back to this process's own: a service run with
systemd's ProtectSystem or ReadOnlyPaths sees its own private, partly read-only view, and that must
never read as a failing disk.

Everything comes from /proc and /sys. Nothing here calls statvfs or touches the filesystems
themselves, so a hung disk can't hang the reading: the mount table says "ro" as soon as the kernel
remounts read-only, and the counters are kernel memory.

Skipped: loop devices and read-only-by-design filesystems (squashfs snaps, ISO images, erofs), and
everything not on a block device (tmpfs, proc, overlay, network mounts). Under WSL, its own system
images too (the kernel headers and modules, /mnt/wsl*, /usr/lib/wsl), which it mounts read-only from
real /dev disks (OPS-152). At most MAX_MOUNTS
filesystems and MAX_DEVICES disks, so an odd box can't flood Pane.

read() never raises: it returns {"mounts": [...], "devices": [...]} with whatever it could read.

Standalone:  python -m telemetry.storage
"""

import os
import re
import sys

MAX_MOUNTS = 16
MAX_DEVICES = 32

# Read-only by design, so "ro" there is normal and says nothing about a disk.
_ALWAYS_RO = {"squashfs", "iso9660", "udf", "erofs", "cramfs"}
# Block devices that aren't disks: their errors and read-only state belong to whatever is under them.
_NOT_DISKS = re.compile(r"^(loop|ram|zram|dm-|md|sr|fd|nbd)")
# Virtual disks, by /sys/block/<dev>/device/vendor or model (OPS-152). Linode: "QEMU" / "QEMU HARDDISK".
_VIRTUAL_VENDORS = ("QEMU", "Msft", "VMware", "Google")
_VIRTUAL_MODELS = ("QEMU", "VBOX", "Virtual Disk", "VMware Virtual")
# WSL's own read-only system images, mounted from real /dev disks (silverpancake, Dec 3).
_WSL_SYSTEM = re.compile(r"^/(mnt/wslg?(/|$)|usr/lib/wsl(/|$)|usr/lib/modules/[^/]*microsoft|usr/src/linux-headers-[^/]*microsoft)",
                         re.IGNORECASE)
BLOCKDEV_MODES = ("auto", "all", "none")


def _unescape(s):
    """/proc/mounts writes space, tab, newline and backslash in paths as \\ooo octal."""
    return re.sub(r"\\([0-7]{3})", lambda m: chr(int(m.group(1), 8)), s)


def _read_text(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except (OSError, UnicodeDecodeError):
        return ""


def is_wsl(proc_root="/proc"):
    """True under Windows' WSL, whose kernel release says so ("6.18.58.1-microsoft-standard-WSL2")."""
    return "microsoft" in _read_text(os.path.join(proc_root, "sys", "kernel", "osrelease")).lower()


def is_virtual(sys_root, name):
    """True for a disk whose vendor or model names a hypervisor's virtual disk."""
    dev = os.path.join(sys_root, "block", name, "device")
    vendor, model = _read_text(os.path.join(dev, "vendor")), _read_text(os.path.join(dev, "model"))
    return vendor.startswith(_VIRTUAL_VENDORS) or model.startswith(_VIRTUAL_MODELS)


def _read_int(path, base=10):
    try:
        with open(path) as f:
            return int(f.read().strip(), base)
    except (OSError, ValueError):
        return None


MOUNT_TABLES = ("/proc/1/mounts", "/proc/self/mounts")


def mounts(mounts_path=MOUNT_TABLES, sys_root="/sys", resolve=os.path.realpath, wsl=None, skipped=None):
    """The real filesystems: [{"mount", "readonly", "errors"}], one per mount point, in table order.
    mounts_path is a path or a list of them; the first one that can be read is used. wsl=None finds
    out from the kernel. skipped, a dict, gets the WSL system mounts left out on purpose under "wsl", in the
    same shape, so the lines they'd have made can be counted (OPS-174)."""
    if wsl is None:
        wsl = is_wsl()
    rows = None
    for path in ([mounts_path] if isinstance(mounts_path, str) else mounts_path):
        try:
            with open(path) as f:
                rows = f.read().splitlines()
            break
        except OSError:
            continue
    if rows is None:
        return []
    found, wsl_skipped = {}, {}
    for row in rows:
        parts = row.split()
        if len(parts) < 4:
            continue
        device, mount, fstype, options = _unescape(parts[0]), _unescape(parts[1]), parts[2], parts[3]
        if fstype in _ALWAYS_RO:
            continue
        if fstype != "zfs" and not device.startswith("/dev/"):
            continue
        if device.startswith("/dev/loop"):
            continue
        errors = None
        if fstype == "ext4":
            errors = _read_int(os.path.join(sys_root, "fs", "ext4", os.path.basename(resolve(device)), "errors_count"))
        row_out = {"mount": mount, "readonly": 1 if "ro" in options.split(",") else 0, "errors": errors}
        if wsl and _WSL_SYSTEM.match(mount):
            wsl_skipped[mount] = row_out
            continue
        # A later line for the same mount point is what's mounted there now (it covers the earlier one).
        found.pop(mount, None)
        found[mount] = row_out
    if skipped is not None:
        skipped["wsl"] = list(wsl_skipped.values())
    return list(found.values())[:MAX_MOUNTS]


def devices(sys_root="/sys", mode="auto", skipped=None):
    """Disks with a failed-command counter: [{"device", "io_errors"}], sorted by name. mode is
    TELEMETRY_BLOCKDEV: auto skips virtual disks, all keeps them, none sends no disk. skipped, a dict, gets
    the virtual disks auto left out under "vdisk", in the same shape (OPS-174). none isn't counted: that's
    the box's own setting, the same before and after an update."""
    if mode == "none":
        return []
    block = os.path.join(sys_root, "block")
    try:
        names = sorted(os.listdir(block))
    except OSError:
        return []
    out, vdisk = [], []
    for name in names:
        if _NOT_DISKS.match(name):
            continue
        n = _read_int(os.path.join(block, name, "device", "ioerr_cnt"), 0)   # "0x1a": base 0 reads the 0x
        if mode != "all" and is_virtual(sys_root, name):
            if n is not None:
                vdisk.append({"device": name, "io_errors": n})
            continue
        if n is not None:
            out.append({"device": name, "io_errors": n})
        if len(out) >= MAX_DEVICES:
            break
    if skipped is not None:
        skipped["vdisk"] = vdisk
    return out


def read(mounts_path=MOUNT_TABLES, sys_root="/sys", resolve=os.path.realpath, blockdev="auto", wsl=None):
    """{"mounts": [...], "devices": [...], "left_out": {"vdisk": [...], "wsl": [...]}}: left_out holds what was
    skipped on purpose, in the same shapes, for the updater's health check (OPS-174). Never raises."""
    result = {"mounts": [], "devices": [], "left_out": {"vdisk": [], "wsl": []}}
    try:
        result["mounts"] = mounts(mounts_path, sys_root, resolve, wsl, skipped=result["left_out"])
    except Exception as e:   # a bug here must not cost the rest of the reading
        print(f"storage: mount table read failed: {type(e).__name__}: {e}", file=sys.stderr, flush=True)
    try:
        result["devices"] = devices(sys_root, blockdev, skipped=result["left_out"])
    except Exception as e:
        print(f"storage: disk error counters read failed: {type(e).__name__}: {e}", file=sys.stderr, flush=True)
    return result


if __name__ == "__main__":
    import json
    print(json.dumps(read(), indent=2, ensure_ascii=False))
