"""Freeze only local inodes hidden by the Docker host's NFS mounts."""

import os
import stat
import subprocess
import sys
from pathlib import Path


def entries(path):
    info = path.lstat()
    directory = stat.S_ISDIR(info.st_mode)
    if not directory and not (stat.S_ISREG(info.st_mode) and info.st_nlink == 1):
        raise SystemExit(f"Unexpected link or special file under NFS mount: {path}")
    yield path
    if directory:
        for child in path.iterdir():
            yield from entries(child)


def immutable(path):
    flags = subprocess.check_output(["lsattr", "-d", path]).split()[0]
    return b"i" in flags


os.unshare(os.CLONE_NEWNS)
subprocess.run(["mount", "--make-rprivate", "/"], check=True)
subprocess.run(["mount", "--bind", "/mnt", "/mnt"], check=True)
filesystem = subprocess.check_output(["findmnt", "-nro", "FSTYPE", "-M", "/mnt"], text=True).strip()
if filesystem not in {"ext4", "xfs"}:
    raise SystemExit(f"Unsupported /mnt backing filesystem: {filesystem}")

targets = [Path(name) for name in sys.argv[1:]]
for target in targets:
    if target.parent != Path("/mnt") or target.name == ".." or target.is_symlink():
        raise SystemExit(f"Expected a direct local directory under /mnt: {target}")
    target.mkdir(exist_ok=True)
    for path in entries(target):
        immutable(path)

for target in targets:
    for path in entries(target):
        if not immutable(path):
            subprocess.run(["chattr", "+i", path], check=True)
            if not immutable(path):
                raise SystemExit(f"Cannot protect {path}")
            print(f"Protected {path}")
