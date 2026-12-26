import argparse
import hashlib
import json
import os
import sqlite3
import stat
from pathlib import Path


DATABASES = {
    **{app: (f'{app}.db', 'logs.db') for app in ('radarr', 'sonarr', 'lidarr', 'prowlarr')},
    'recyclarr': ('state/server.db',),
    'qbittorrent': (),
    'qbitwebui': ('qbitwebui.db',),
    'sabnzbd': ('admin/history1.db',),
    'seerr': ('db/db.sqlite3',),
}


def database_counts(path):
    if not path.is_file():
        raise ValueError('missing required database')
    with sqlite3.connect(f'{path.as_uri()}?mode=ro', uri=True) as connection:
        connection.execute('BEGIN')
        if connection.execute('PRAGMA integrity_check').fetchall() != [('ok',)]:
            raise ValueError('integrity check failed')
        tables = connection.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY name")
        counts = []
        for name, in tables:
            quoted = name.replace('"', '""')
            counts.append(connection.execute(f'SELECT count(*) FROM "{quoted}"').fetchone()[0])
        return counts


def manifest(directory):
    result = hashlib.sha256()
    files = 0
    for path in sorted(directory.rglob('*')):
        st = path.lstat()
        if path.name.endswith('-shm') or stat.S_ISSOCK(st.st_mode):
            continue
        if stat.S_ISLNK(st.st_mode):
            contents = b'link\0' + os.fsencode(os.readlink(path))
        elif stat.S_ISREG(st.st_mode):
            with path.open('rb') as source:
                contents = b'file\0' + hashlib.file_digest(source, 'sha256').digest()
        else:
            continue
        result.update(os.fsencode(path.relative_to(directory)) + b'\0' + hashlib.sha256(contents).digest())
        files += 1
    return {'entries': files, 'sha256': result.hexdigest()}


def torrent_counts(directory, expected):
    def stems(extension):
        files = sorted(directory.glob(f'*{extension}'))
        if any(f.is_symlink() or not f.is_file() or f.stat().st_size == 0 for f in files):
            raise ValueError('non-regular or empty torrent or resume data')
        return {f.stem for f in files}

    torrents = stems('.torrent')
    resumes = stems('.fastresume')
    if torrents != resumes or len(torrents) != expected:
        raise ValueError(f'torrent parity failed: expected {expected}, torrent {len(torrents)}, resume {len(resumes)}, paired {len(torrents & resumes)}')
    return {'torrents': len(torrents), 'resumes': len(resumes)}


def main():
    parser = argparse.ArgumentParser(description='Compare stopped app state before any restored settings edits.')
    parser.add_argument('app', choices=DATABASES)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--torrents', type=int)
    parser.add_argument('--expect-json')
    args = parser.parse_args()
    if args.app == 'qbittorrent' and (args.torrents is None or args.torrents < 0):
        parser.error('qBittorrent file backend requires --torrents with the source inventory count')
    try:
        p = args.directory.resolve(strict=True)
        if not p.is_dir():
            raise ValueError('state directory unavailable')
        report = {'app': args.app, 'database_row_counts': {}}
        for db in DATABASES[args.app]:
            try:
                report['database_row_counts'][db] = database_counts(p / db)
            except (OSError, sqlite3.Error, ValueError):
                parser.exit(1, f'{args.app}: {db}: missing, unreadable, or failed SQLite integrity/count check\n')
        if args.app == 'qbitwebui' and not (p / '.salt').is_file():
            raise ValueError('missing qbitwebui salt')
        if args.app == 'qbittorrent':
            report.update(torrent_counts(p / 'qBittorrent' / 'BT_backup', args.torrents))
        report.update(manifest(p))
        if args.expect_json:
            expected = json.loads(args.expect_json)
            if not isinstance(expected, dict) or report != expected:
                differing = ', '.join(key for key in report if not isinstance(expected, dict) or report[key] != expected.get(key))
                parser.exit(1, f'{args.app}: source/destination mismatch ({differing or "baseline format"})\n')
        print(json.dumps(report, sort_keys=True))
    except ValueError as error:
        parser.exit(1, f'{args.app}: parity failed ({error if not isinstance(error, json.JSONDecodeError) else "invalid baseline"})\n')
    except OSError:
        parser.exit(1, f'{args.app}: parity failed (unreadable state or baseline)\n')


if __name__ == '__main__':
    main()
