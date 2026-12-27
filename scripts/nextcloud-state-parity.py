#!/usr/bin/env python3
import argparse
import hashlib
import json
import os
import stat
from pathlib import Path


def manifest(root, html):
    if not root.is_dir() or root.is_symlink():
        raise ValueError('missing tree')
    if html and (not (root / 'data').is_dir() or (root / 'data').is_symlink()):
        raise ValueError('HTML copy has no standalone data mountpoint')
    device = root.stat().st_dev
    digest = hashlib.sha256()
    entries = 0
    regular_files = 0

    def record(path):
        nonlocal entries, regular_files
        st = path.lstat()
        if st.st_dev != device:
            raise ValueError('unexpected mount in tree')
        if stat.S_ISDIR(st.st_mode):
            value = None
        elif stat.S_ISLNK(st.st_mode):
            value = os.readlink(path)
        elif stat.S_ISREG(st.st_mode):
            regular_files += 1
            contents = hashlib.sha256()
            with path.open('rb') as file:
                for chunk in iter(lambda: file.read(1024 * 1024), b''):
                    contents.update(chunk)
            value = contents.hexdigest()
        else:
            raise ValueError('unexpected inode type in cold copy')
        row = [str(path.relative_to(root)), st.st_mode, st.st_uid, st.st_gid, value]
        digest.update(json.dumps(row, ensure_ascii=True).encode('ascii') + b'\n')
        entries += 1
        if stat.S_ISDIR(st.st_mode) and not (html and path == root / 'data'):
            for child in sorted(path.iterdir()):
                if child == root / 'lost+found' and stat.S_ISDIR(child.lstat().st_mode) and not any(child.iterdir()):
                    continue
                record(child)

    record(root)
    if regular_files == 0:
        raise ValueError('tree has no regular files')
    return {'entries': entries, 'sha256': digest.hexdigest()}


def main():
    parser = argparse.ArgumentParser(description='Compare cold Nextcloud tree contents and numeric ownership/modes.')
    parser.add_argument('directory')
    parser.add_argument('--html', action='store_true', help='hash the data mountpoint, not its contents')
    parser.add_argument('--expect-json')
    args = parser.parse_args()
    try:
        if not args.directory:
            raise ValueError('empty directory argument')
        actual = manifest(Path(args.directory), args.html)
        if args.expect_json is not None and json.loads(args.expect_json) != actual:
            parser.exit(1, 'Nextcloud tree parity mismatch\n')
    except (OSError, ValueError, RecursionError):
        parser.exit(1, 'Nextcloud tree parity failed: invalid manifest or unreadable tree\n')
    print(json.dumps(actual, sort_keys=True))


if __name__ == '__main__':
    main()
