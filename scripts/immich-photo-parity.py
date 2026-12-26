import argparse
import csv
import hashlib
import json
import os
import re
import stat
import sys
from pathlib import Path, PurePosixPath


MEDIA = PurePosixPath('/usr/src/app/upload')
MARKERS = ('upload', 'library', 'thumbs', 'encoded-video', 'profile', 'backups')


class ParityError(ValueError):
    pass


def absolute(path):
    if not path.is_absolute():
        raise ParityError('absolute paths required')
    return path.resolve()


def locations(args):
    root, peer, out = map(absolute, (args.photos, args.other_photos, args.reports))
    if not out.is_dir() or (not args.check_output and not root.is_dir()):
        raise ParityError('photo root or report directory missing')
    for path in (out, Path.cwd()):
        for tree in (root, peer):
            if path.is_relative_to(tree) or (tree.is_dir() and any(
                parent.samefile(tree) for parent in (path, *path.parents)
            )):
                raise ParityError('working and report directories must be outside both photo trees')
    attrs = out.stat()
    if attrs.st_uid != os.getuid() or attrs.st_mode & 0o077:
        raise ParityError('report directory must be private and owned by the checker')
    if os.geteuid() == 0:
        raise ParityError('run as the unprivileged photo reader')
    return root, out


def inventory(rows):
    database = hashlib.sha256()
    paths = {}
    originals = 0
    expected = None
    complete = False
    for row in rows:
        if not row or complete:
            raise ParityError('invalid or trailing database report data')
        if row == ['complete']:
            complete = True
        elif row[0] in ('original', 'file'):
            original = row[0] == 'original'
            if len(row) != (4 if original else 2):
                raise ParityError('malformed database file reference')
            stored = PurePosixPath(row[1])
            if '..' in stored.parts or not stored.is_relative_to(MEDIA):
                raise ParityError('database reference outside pinned media root')
            name = stored.relative_to(MEDIA).as_posix()
            if original:
                if stored.name == '.immich':
                    raise ParityError('mount marker is not an original asset')
                originals += 1
                if row[2] != 'sha1' or not re.fullmatch(r'[0-9a-f]{40}', row[3]):
                    raise ParityError('original has no supported content checksum')
                if paths.get(name) not in (None, row[3]):
                    raise ParityError('conflicting original checksums for one file')
                paths[name] = row[3]
            else:
                paths.setdefault(name, None)
        else:
            if row[0] == 'asset-count':
                if expected is not None or len(row) != 2:
                    raise ParityError('invalid asset count')
                expected = int(row[1])
            database.update(json.dumps(row, ensure_ascii=True).encode() + b'\n')
    if not complete or not expected or expected != originals:
        raise ParityError('incomplete inventory or no verified asset count')
    return database.hexdigest(), paths, originals


def walk_error(error):
    raise error


def tree_digest(root, paths):
    result = hashlib.sha256()
    for name in MARKERS:
        if not stat.S_ISREG((root / name / '.immich').lstat().st_mode):
            raise ParityError('missing or non-regular mount marker')
    for directory, dirs, files in os.walk(root, onerror=walk_error):
        dirs.sort()
        parent = Path(directory)
        for dirname in dirs:
            if not stat.S_ISDIR((parent / dirname).lstat().st_mode):
                raise ParityError('non-directory entry in photo tree')
        for filename in sorted(files):
            path = parent / filename
            if not stat.S_ISREG(path.lstat().st_mode):
                raise ParityError('non-regular file in photo tree')
            relative = path.relative_to(root).as_posix()
            expected = paths.pop(relative, None)
            sha256 = hashlib.sha256()
            sha1 = hashlib.sha1() if expected else None
            with path.open('rb') as photo:
                while block := photo.read(1024 * 1024):
                    sha256.update(block)
                    if sha1 is not None:
                        sha1.update(block)
            if sha1 is not None and sha1.hexdigest() != expected:
                raise ParityError('original content checksum mismatch')
            result.update(os.fsencode(relative) + b'\0' + sha256.digest())
    if paths:
        raise ParityError('missing database-referenced file')
    return result.hexdigest()


def main():
    parser = argparse.ArgumentParser(description='Check a frozen Immich database and photo tree without logging names.')
    parser.add_argument('side', choices=('source', 'target'))
    for name in ('photos', 'other-photos', 'reports'):
        parser.add_argument(f'--{name}', type=Path, required=True)
    parser.add_argument('--check-output', action='store_true')
    args = parser.parse_args()
    os.umask(0o077)
    try:
        root, out = locations(args)
    except (OSError, ValueError):
        parser.exit(2, 'unsafe photo checker paths or permissions\n')
    if args.check_output:
        return
    try:
        with (out / f'{args.side}.checker.log').open('x', encoding='utf-8') as log:
            try:
                database, paths, count = inventory(csv.reader(sys.stdin, strict=True))
                photos = tree_digest(root, paths)
                with (out / f'{args.side}.report').open('x', encoding='utf-8') as report:
                    json.dump({'database': database, 'photos': photos, 'originals': count}, report, sort_keys=True)
                    report.write('\n')
            except (OSError, ValueError, csv.Error) as error:
                reason = str(error) if isinstance(error, ParityError) else 'unreadable file or invalid inventory stream'
                log.write(reason + '\n')
                parser.exit(1, 'parity failed; see private checker log\n')
    except OSError:
        parser.exit(2, 'cannot create private checker log\n')


if __name__ == '__main__':
    main()
