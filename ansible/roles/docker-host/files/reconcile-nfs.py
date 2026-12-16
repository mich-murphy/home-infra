"""Apply live NFS options to a pinned mount, never a replacement at its path."""

import os
import subprocess
import sys
from pathlib import Path


def refuse(reason):
    raise SystemExit(f"{target}: {reason}; refusing an unsafe source swap")


def inspect_mount(allow_idle=False):
    probe = subprocess.run(
        ["findmnt", "--nocanonicalize", "--uniq", "-nro", "ID,SOURCE,FSTYPE,OPTIONS", "-M", target],
        text=True, stdout=subprocess.PIPE, check=False,
    )
    if probe.returncode == 1:
        return None
    probe.check_returncode()
    mount_id, source, kind, options = probe.stdout.split()
    if allow_idle and (source, kind) == ("systemd-1", "autofs"):
        backing = subprocess.check_output(
            ["findmnt", "--fstab", "-nro", "SOURCE,FSTYPE", "-M", target], text=True,
        ).split()
        if backing == [expected, "nfs4"]:
            return "idle"
    if source != expected or kind not in {"nfs", "nfs4"}:
        refuse(f"found {source} {kind}")
    return mount_id, set(options.split(","))


def remount(mount_id):
    fd = os.open(target, os.O_PATH | os.O_DIRECTORY | os.O_NOFOLLOW)
    if f"mnt_id:\t{mount_id}" not in Path(f"/proc/self/fdinfo/{fd}").read_text().splitlines():
        refuse("mount changed during inspection")
    os.fchdir(fd)
    subprocess.run(
        ["mount", "--internal-only", "--no-canonicalize", "-o", "remount," + options, expected, "."],
        check=True,
    )
    print(f"Remounted {target}")


target, expected, options, fstab = sys.argv[1:]
required = {
    opt for opt in options.split(",")
    if opt in {"rw", "ro", "hard"} or opt.startswith(("vers=", "proto="))
}
current = inspect_mount(allow_idle=True)
if current == "idle":
    sys.exit(0)
if current is None:
    unit = subprocess.check_output(["systemd-escape", "--path", "--suffix=mount", target], text=True)
    subprocess.run(["systemctl", "start", unit.strip()], check=True)
    print(f"Mounted {target}")
    current = inspect_mount()
elif fstab == "changed" or not required.issubset(current[1]):
    remount(current[0])
    after = inspect_mount()
    if after is None or after[0] != current[0]:
        refuse("mount changed during remount")
    current = after
if current is None or not required.issubset(current[1]):
    raise SystemExit(f"{target}: expected {expected} with {sorted(required)}, observed {current}")
