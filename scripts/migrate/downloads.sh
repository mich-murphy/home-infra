#!/usr/bin/env bash
# qBittorrent, SABnzbd and qbitwebui migration (Compose project `downloads`, namespace `arrs`).
# Dump from docker-host (read-only), restore into the cluster KUBECONFIG points at, create the
# dev stand-in for the download folders, and verify the copies.
#
#   MIGRATE_SOURCE_HOST=user@host downloads.sh dump <dir>
#   downloads.sh restore <dir>
#   MIGRATE_SOURCE_HOST=user@host downloads.sh sample <dir>      # DEV ONLY
#   MIGRATE_SOURCE_HOST=user@host downloads.sh dev-keys          # DEV ONLY
#   MIGRATE_SOURCE_HOST=user@host downloads.sh verify <dir>
#   APPS="sabnzbd" limits dump, restore and verify to some of the three.
#   HOLD_TORRENTS=0 (restore and verify) is for cutover only, see below.
#   SOURCE_STOPPED=1 (dump and verify) checks that the original containers have exited
#   rather than asking them to answer their healthchecks. Use it for the final cold dump
#   into an empty directory and for offline cutover verification. Stop the containers,
#   do not remove them.
#   VERIFY_ROUTES=1 (verify) expects the cutover-only routes to be open and asks Radarr,
#   Sonarr and Lidarr to test their stored clients (POST downloadclient/testall on each copy).
#   By default verify expects the routes to be closed.
#
# What is carried per app (and why):
#   qbittorrent  qBittorrent/ without logs/, lockfile and ipc-socket: qBittorrent.conf (settings
#                and the web login), categories.json, watched_folders.json, rss/, GeoDB/ (fetched
#                from the internet), qBittorrent-data.conf (totals) and BT_backup/ (one .torrent
#                and one .fastresume per torrent, and the queue order).
#   sabnzbd      sabnzbd.ini (settings, servers, categories, API keys), admin/ (history
#                database, queue, totals) and nzb-backup/ (the NZB files behind the history).
#   qbitwebui    qbitwebui.db with its -wal (users, sessions, the stored qBittorrent login,
#                transfer statistics) and .salt (with ENCRYPTION_KEY it decrypts that login).
# Not carried, recorded as counts in not-carried.txt: log directories, qBittorrent's .cache,
# SABnzbd's empty default Downloads/ and backup/, sabnzbd.ini.bak, shell history, and old
# database backups beside qbitwebui.db.
#
# Dump method: the apps keep running, so each app's files are read in one read-only `sudo tar`
# stream. A hash list and a size-and-mtime list of the same files are taken on the source
# before and after the stream; the copy is accepted when both lists are unchanged and the
# hashes of the tar's members equal the list. SABnzbd's history database is in rollback-journal
# mode: a copy taken while a `-journal` file exists is refused. qbitwebui's database is in WAL
# mode (https://www.sqlite.org/wal.html). PRAGMA integrity_check runs on a laptop copy of each.
# Nothing is written on docker-host and nothing is stopped.
#
# The hold. The copies hold the originals' torrents (with private-tracker passkeys) and Usenet
# server logins, and run beside the originals until cutover. Three things keep them still:
# the namespace's default-deny policy (no internet), read-only download mounts, and
#   - qBittorrent: restore marks every torrent stopped in its .fastresume file (paused=1,
#     auto_managed=0, the way qBittorrent itself stores a stopped torrent:
#     src/base/bittorrent/bencoderesumedatastorage.cpp at release-5.2.4). On the copy only.
#   - SABnzbd: the Deployment starts it with --pause.
# HOLD_TORRENTS=0 restores the torrents as dumped; use it only at cutover, after the originals
# are stopped, and verify with HOLD_TORRENTS=0 too.
#
# verify compares each copy with the dump and with the original. It changes nothing on the
# copies: qBittorrent and Prowlarr are read with the logins qbitwebui stores, decrypted inside
# the qbitwebui pod by the app's own code, and SABnzbd with its own key inside its pod. No
# credential leaves a pod.
set -euo pipefail
umask 077

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
# shellcheck source-path=SCRIPTDIR
. "$HERE/lib.sh"

NS=arrs
KS=downloads
APPS=${APPS:-"qbittorrent sabnzbd qbitwebui"}
HOLD_TORRENTS=${HOLD_TORRENTS:-1}
VERIFY_ROUTES=${VERIFY_ROUTES-0}
# The user the Compose containers drop to and the owner of the downloads.
RUN_UID=1215
SAMPLE_NS=downloads-sample
# The arrs stand-in: its torrents/ and usenet/ folders are the dev volumes downloads-torrents
# and downloads-usenet.
DEV_HOSTPATH=/var/lib/dev-volumes/arrs-media
SRC_TORRENTS=/mnt/data/torrents
SAMPLE_COUNT=${SAMPLE_COUNT:-3}
SAMPLE_MAX_MIB=${SAMPLE_MAX_MIB:-300}

usage() { die "usage: $0 dump <dir> | restore <dir> | sample <dir> | dev-keys | verify <dir>"; }
kv() { awk -F= -v k="$1" '$1 == k { print substr($0, length(k) + 2) }' "$2"; }
now() { date +%s; }
sha() { shasum -a 256 | cut -c1-64; }
h16() { shasum -a 256 | cut -c1-16; }
src_dir() { echo "/var/lib/docker/volumes/$1-data/_data"; }
port_of() { case $1 in qbitwebui) echo 3000 ;; *) echo 8080 ;; esac; }
claim_of() { case $1 in qbitwebui) echo qbitwebui-data ;; *) echo "$1-config" ;; esac; }
mount_of() { case $1 in qbitwebui) echo /data ;; *) echo /config ;; esac; }
# src_get <words>: src_run, retried once (SSH to docker-host times out now and then).
src_get() { src_run "$@" || { sleep 3; src_run "$@"; }; }

# sel <app>: sets SEL to the `find` arguments (run in the app's volume) that select the
# carried files, and NOT to the paths left behind.
sel() {
  case $1 in
    qbittorrent)
      SEL=(. -path ./qBittorrent/logs -prune -o -path './qBittorrent/*' ! -name lockfile ! -name ipc-socket)
      NOT=(qBittorrent/logs .cache qBittorrent/lockfile qBittorrent/ipc-socket)
      ;;
    sabnzbd)
      SEL=(. '(' -path ./sabnzbd.ini -o -path './admin/*' -o -path './nzb-backup/*' ')')
      NOT=(logs Downloads backup sabnzbd.ini.bak .bash_history)
      ;;
    qbitwebui)
      SEL=(. -maxdepth 1 '(' -name qbitwebui.db -o -name qbitwebui.db-wal -o -name .salt ')')
      NOT=(qbitwebui.db-shm)
      ;;
    *) die "unknown app $1" ;;
  esac
}

# tar_hashes <tar>: "sha256  path" of every regular file in a tar, without extracting it
# (the macOS filesystem is case-insensitive, and SABnzbd's NZB names differ only by case).
TAR_HASH_PY=$(cat <<'PY'
import hashlib, sys, tarfile
with tarfile.open(sys.argv[1]) as t:
    for m in t:
        if m.isfile():
            h = hashlib.sha256()
            f = t.extractfile(m)
            for b in iter(lambda: f.read(1 << 20), b""):
                h.update(b)
            print(h.hexdigest() + "  " + m.name)
PY
)
tar_hashes() { python3 -I -c "$TAR_HASH_PY" "$1" | LC_ALL=C sort; }

# BT_PY: reads qBittorrent's bencoded files. Runs on this machine (python3 -I -c) and, for
# `pieces`, inside the qBittorrent pod (python3 -). Subcommands:
#   count <tar>                    torrents=, stored_stopped=, hashes= of a dump tar
#   hold <tar> <out tar>           copy the tar with every torrent marked stopped; prints how
#                                  many .fastresume files it changed
#   compare-live-resume <config>  compare dump tar on stdin to the living pod
#   select <tar> <count> <bytes>   the smallest complete torrents below /data/torrents:
#                                  "infohash<TAB>bytes<TAB>path below /data/torrents" per file
#   pieces <BT_backup dir> <infohash>...   ok, bad or missing per torrent: the files at its
#                                  save path against the SHA-1 piece hashes in its .torrent
BT_PY=$(cat <<'PY'
import hashlib, io, os, sys, tarfile

ROOT = "/data/torrents"


def bdecode(b, i=0):
    c = b[i:i + 1]
    if c == b"i":
        e = b.index(b"e", i)
        return int(b[i + 1:e]), e + 1
    if c == b"l":
        i += 1
        out = []
        while b[i:i + 1] != b"e":
            v, i = bdecode(b, i)
            out.append(v)
        return out, i + 1
    if c == b"d":
        i += 1
        out = {}
        while b[i:i + 1] != b"e":
            k, i = bdecode(b, i)
            v, i = bdecode(b, i)
            out[k] = v
        return out, i + 1
    colon = b.index(b":", i)
    n = int(b[i:colon])
    return b[colon + 1:colon + 1 + n], colon + 1 + n


def bencode(v):
    if isinstance(v, int):
        return b"i%de" % v
    if isinstance(v, bytes):
        return b"%d:%s" % (len(v), v)
    if isinstance(v, list):
        return b"l" + b"".join(bencode(x) for x in v) + b"e"
    return b"d" + b"".join(bencode(k) + bencode(x) for k, x in sorted(v.items())) + b"e"


def stopped(d):
    return d.get(b"paused") == 1 and d.get(b"auto_managed") == 0


def load(path):
    tor, res = {}, {}
    with tarfile.open(path) as t:
        for m in t:
            if not m.isfile() or "/BT_backup/" not in m.name:
                continue
            stem, ext = os.path.splitext(os.path.basename(m.name))
            if ext == ".torrent":
                tor[stem] = bdecode(t.extractfile(m).read())[0]
            elif ext == ".fastresume":
                res[stem] = bdecode(t.extractfile(m).read())[0]
    return tor, res


def files_of(tor, res):
    info = tor[b"info"]
    save = res[b"save_path"].decode("utf-8")
    name = info[b"name"].decode("utf-8")
    if b"files" in info:
        return save, [(name + "/" + "/".join(c.decode("utf-8") for c in f[b"path"]), f[b"length"], f.get(b"attr", b"")) for f in info[b"files"]]
    return save, [(name, info[b"length"], b"")]


def decode_resume(data):
    decoded, end = bdecode(data)
    if not isinstance(decoded, dict) or end != len(data) or bencode(decoded) != data:
        raise ValueError("noncanonical fastresume")
    return decoded


def read_resume_tar(stream):
    files = {}
    with tarfile.open(fileobj=stream, mode="r|*") as archive:
        for member in archive:
            name = member.name.removeprefix("./")
            if not member.isfile() or not name.startswith("qBittorrent/BT_backup/") or not name.endswith(".fastresume"):
                continue
            if name in files:
                raise ValueError("duplicate fastresume")
            files[name] = decode_resume(archive.extractfile(member).read())
    while stream.read(1 << 20):
        pass
    return files


def check_live_resumes(stream, config, stamped, cleared):
    before = read_resume_tar(stream)
    backup = os.path.join(config, "qBittorrent", "BT_backup")
    with os.scandir(backup) as listing:
        files = {"qBittorrent/BT_backup/" + e.name: e.path for e in listing if e.name.endswith(".fastresume") and e.is_file(follow_symlinks=False)}
    changes = dict.fromkeys(stamped | cleared, 0)
    different = len(before.keys() ^ files.keys())
    for name in before.keys() & files.keys():
        with open(files[name], "rb") as f:
            actual = decode_resume(f.read())
        stable_mismatch = False
        for key in before[name].keys() | actual.keys():
            old, new = before[name].get(key), actual.get(key)
            if old == new:
                continue
            if (key in stamped and type(old) is int and type(new) is int) or (
                key in cleared and isinstance(old, bytes) and key not in actual
            ):
                changes[key] += 1
            else:
                stable_mismatch = True
        different += stable_mismatch
    return len(before), different, changes


cmd = sys.argv[1]
if cmd == "count":
    tor, res = load(sys.argv[2])
    print("torrents=%d" % len(res))
    print("torrent_files=%d" % len(set(tor) & set(res)))
    print("stored_stopped=%d" % sum(1 for d in res.values() if stopped(d)))
    print("hashes=%s" % hashlib.sha256("\n".join(sorted(res)).encode()).hexdigest()[:16])
elif cmd == "hold":
    n = 0
    with tarfile.open(sys.argv[2]) as t, tarfile.open(sys.argv[3], "w", format=tarfile.GNU_FORMAT) as o:
        for m in t:
            if not m.isfile():
                continue
            data = t.extractfile(m).read()
            if "/BT_backup/" in m.name and m.name.endswith(".fastresume"):
                d, end = bdecode(data)
                if end != len(data) or bencode(d) != data:
                    sys.exit("a .fastresume file does not re-encode to the same bytes")
                if not stopped(d):
                    d[b"paused"] = 1
                    d[b"auto_managed"] = 0
                    data = bencode(d)
                    n += 1
            m.size = len(data)
            m.uid = m.gid = 0
            m.uname = m.gname = ""
            o.addfile(m, io.BytesIO(data))
    print(n)
elif cmd == "compare-live-resume":
    # Measured on an isolated restart: libtorrent updates these integer timers/scrape
    # counters and can drop its cached peer lists when it has no peers. Only allow the
    # observed deletion for peer lists; don't ignore replacement or addition.
    # https://github.com/arvidn/libtorrent/blob/v2.0.15/src/write_resume_data.cpp
    stamped = {b'active_time', b'finished_time', b'num_complete', b'num_downloaded', b'num_incomplete', b'seeding_time'}
    cleared = {b"peers", b"peers6"}
    try:
        _, different, changes = check_live_resumes(sys.stdin.buffer, sys.argv[2], stamped, cleared)
    except (OSError, ValueError, TypeError, KeyError, IndexError, tarfile.TarError):
        sys.exit("could not compare canonical resume data")
    print("different=%d" % different)
    print("stamped=" + " ".join("%s=%d" % (k.decode("ascii"), changes[k]) for k in sorted(changes)))
elif cmd == "select":
    tor, res = load(sys.argv[2])
    want, budget = int(sys.argv[3]), int(sys.argv[4])
    cands = []
    for stem in sorted(set(tor) & set(res)):
        d = res[stem]
        if d.get(b"mapped_files"):
            continue
        p = d.get(b"pieces", b"")
        if not p or not all(x & 1 for x in p):
            continue
        try:
            save, files = files_of(tor[stem], d)
        except (KeyError, UnicodeDecodeError):
            continue
        if save != ROOT and not save.startswith(ROOT + "/"):
            continue
        if len(files) > 20 or any(b"p" in a for _, _, a in files):
            continue
        rels = [os.path.relpath(save + "/" + f, ROOT) for f, _, _ in files]
        if any(r.startswith("..") or "\n" in r or "\t" in r or "/../" in "/" + r + "/" for r in rels):
            continue
        cands.append((sum(n for _, n, _ in files), stem, list(zip(rels, [n for _, n, _ in files]))))
    cands.sort()
    used = 0
    for size, stem, files in cands[:want]:
        if used + size > budget:
            break
        used += size
        for rel, n in files:
            print("%s\t%d\t%s" % (stem, n, rel))
elif cmd == "pieces":
    bt = sys.argv[2]
    for stem in sys.argv[3:]:
        try:
            tor = bdecode(open(os.path.join(bt, stem + ".torrent"), "rb").read())[0]
            res = bdecode(open(os.path.join(bt, stem + ".fastresume"), "rb").read())[0]
            save, files = files_of(tor, res)
            info = tor[b"info"]
            plen, want = info[b"piece length"], info[b"pieces"]
            got, buf = [], b""
            for f, n, _ in files:
                with open(save + "/" + f, "rb") as fh:
                    while True:
                        chunk = fh.read(plen - len(buf))
                        if not chunk:
                            break
                        buf += chunk
                        if len(buf) == plen:
                            got.append(hashlib.sha1(buf).digest())
                            buf = b""
            if buf:
                got.append(hashlib.sha1(buf).digest())
            print("ok" if b"".join(got) == want else "bad")
        except (IOError, OSError, KeyError):
            print("missing")
else:
    sys.exit("unknown subcommand")
PY
)
bt() { python3 -I -c "$BT_PY" "$@"; }

tables() { sqlite3 "$1" "select name from sqlite_master where type='table' and name not like 'sqlite_%' order by 1"; }
# db_members <app>: the tar members that make up the app's SQLite database.
db_members() { case $1 in sabnzbd) echo admin/history1.db ;; qbitwebui) echo "qbitwebui.db qbitwebui.db-wal" ;; esac; }
# db_extract <app> <tar> <dir>: put the database at <dir>/db (and <dir>/db-wal).
db_extract() {
  local m
  for m in $(db_members "$1"); do
    case $m in
      *-wal) tar -xOf "$2" "$m" >"$3/db-wal" 2>/dev/null || : >"$3/db-wal" ;;
      *) tar -xOf "$2" "$m" >"$3/db" ;;
    esac
  done
  # Apple's sqlite3 cannot open a WAL-mode database read-only without a -wal file beside it.
  [ "$1" != qbitwebui ] || [ -f "$3/db-wal" ] || : >"$3/db-wal"
}
# analyze <app> <tar> <out>: extract a throwaway copy of the database on this machine, run
# integrity_check, and write integrity=, count.<table>= and sha.<table>= (a hash of the sorted
# rendered rows). Runs in a subshell so that its own exit trap removes the throwaway copy
# (personal data) on failure too. The same sqlite3 build renders the dump and the copy inside
# one verify run, so its rendering cannot differ between them.
analyze() (
  local app=$1 tar=$2 out=$3 t d
  d=$(mktemp -d)
  trap 'rm -rf "$d"' EXIT
  chmod 700 "$d"
  db_extract "$app" "$tar" "$d"
  {
    echo "integrity=$(sqlite3 "$d/db" 'PRAGMA integrity_check;' | tr '\n' ' ' | sed 's/ $//')"
    for t in $(tables "$d/db"); do
      echo "count.$t=$(sqlite3 "$d/db" "select count(*) from \"$t\"")"
      echo "sha.$t=$(sqlite3 "$d/db" "select * from \"$t\"" | LC_ALL=C sort | h16)"
    done
    if [ "$app" = qbitwebui ]; then
      echo "stats.max=$(sqlite3 "$d/db" 'select coalesce(max(timestamp), 0) from transfer_stats')"
      echo "crossseed.enabled=$(sqlite3 "$d/db" 'select count(*) from cross_seed_config where enabled = 1')"
      echo "instances=$(sqlite3 "$d/db" 'select count(*) from instances')"
    fi
  } >"$out"
  chmod 600 "$out"
)
# summarize <app> <tar> <out>: the per-app summary of a dump tar.
summarize() {
  case $1 in
    qbittorrent) bt count "$2" >"$3" ;;
    *) analyze "$1" "$2" "$3" ;;
  esac
  chmod 600 "$3"
}
ini_subsections() { tar -xOf "$1" sabnzbd.ini | awk -v s="[$2]" '/^\[[^[]/ { on = ($0 == s) } on && /^[[:space:]]*\[\[/ { n++ } END { print n + 0 }'; }

# ---------------------------------------------------------------- dump
# Frame short Docker queries on the source host, even when the command emits no newline.
dump_docker() {
  # shellcheck disable=SC2016
  src_framed sh -c 'text=$(docker "$@") && printf "%s\n" "$text" .complete' _ "$@"
}

# src_hashes <app>: "sha256  path" of every carried file, sorted. Reads only.
src_hashes() {
  sel "$1"
  # shellcheck disable=SC2016  # expanded by the remote shell
  SOURCE_STOPPED=1 src_framed sudo -n bash -o pipefail -c 'cd "$1" && shift &&
    find "$@" -type f -printf "%P\0" | LC_ALL=C sort -z | xargs -0 -r sha256sum &&
    printf "%s\n" .complete' _ "$(src_dir "$1")" "${SEL[@]}" | LC_ALL=C sort
}
# src_stats <app>: one hash over "size mtime path" of every carried file.
src_stats() {
  sel "$1"
  # shellcheck disable=SC2016
  SOURCE_STOPPED=1 src_framed sudo -n bash -o pipefail -c 'cd "$1" && shift &&
    find "$@" -type f -printf "%s %T@ %P\n" | LC_ALL=C sort | sha256sum | cut -c1-64 &&
    printf "%s\n" .complete' _ "$(src_dir "$1")" "${SEL[@]}"
}
# src_tar <app>: the carried files as one tar stream on stdout (read-only sudo tar).
src_tar() {
  sel "$1"
  # shellcheck disable=SC2016
  src_run sudo -n bash -o pipefail -c 'cd "$1" && shift && find "$@" -type f -printf "%P\0" | LC_ALL=C sort -z | tar --null --no-recursion -T - -cf -' _ "$(src_dir "$1")" "${SEL[@]}" 2>/dev/null
}

# Check the required regular members in the hash list matched to the archive.
dump_has_required_files() {
  local required
  case $1 in
    qbittorrent) required='qBittorrent/qBittorrent.conf' ;;
    sabnzbd) required='sabnzbd.ini admin/history1.db' ;;
    qbitwebui) required='qbitwebui.db .salt' ;;
    *) return 1 ;;
  esac
  awk -v required="$required" 'BEGIN {n=split(required, a)} {seen[substr($0, 67)]++}
    END {for (i=1; i<=n; i++) if (seen[a[i]] != 1) exit 1}' <<<"$2"
}

# fetch_files <app> <tar>: stream the carried files until the source's hash list and its
# size-and-mtime list are the same before and after the stream and the tar's members equal the
# list. Leaves <tar> and <tar minus .tar>.sha. Sets ATTEMPTS.
fetch_files() {
  local app=$1 out=$2 before after before_list list
  ATTEMPTS=0
  for _ in 1 2 3 4 5 6 7 8; do
    ATTEMPTS=$((ATTEMPTS + 1))
    # Separate the assignments: Bash otherwise returns only the last substitution's status.
    if before=$(src_stats "$app") && [ -n "$before" ] &&
      before_list=$(src_hashes "$app") && [ -n "$before_list" ] &&
      src_tar "$app" >"$out.part" && tar_complete "$out.part" &&
      list=$(src_hashes "$app") && [ -n "$list" ] &&
      after=$(src_stats "$app") && [ "$before" = "$after" ] && [ "$before_list" = "$list" ] &&
      tar_hashes "$out.part" >"${out%.tar}.sha.part" 2>/dev/null &&
      [ "$(sha <"${out%.tar}.sha.part")" = "$(sha <<<"$list")" ] &&
      dump_has_required_files "$app" "$list"; then
      if grep -q -E '  admin/history1\.db-journal$' <<<"$list"; then
        log "$app: the history database had an open transaction (attempt $ATTEMPTS)"
      else
        if ! chmod 600 "$out.part" "${out%.tar}.sha.part" ||
          ! mv "${out%.tar}.sha.part" "${out%.tar}.sha"; then break; fi
        if ! mv "$out.part" "$out"; then
          rm -f "${out%.tar}.sha"
          break
        fi
        return 0
      fi
    fi
    [ "$SOURCE_STOPPED" = 0 ] || break
    log "$app: a carried file read failed or changed during the copy (attempt $ATTEMPTS); retrying"
    sleep 3
  done
  rm -f "$out.part" "${out%.tar}.sha.part"
  return 1
}

# src_healthy <app>: the request the Compose healthcheck makes, inside the container.
src_healthy() {
  case $1 in
    qbitwebui) src_get docker exec qbitwebui wget -q --spider http://127.0.0.1:3000/ >/dev/null 2>&1 ;;
    *) [ "$(src_get docker exec "$1" curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/)" = 200 ] ;;
  esac
}

safety_flags() {
  case $HOLD_TORRENTS in 0|1) ;; *) die 'HOLD_TORRENTS must be 0 or 1' ;; esac
  source_validate_mode
}

dump_app() {
  local app=$1 d=$2/$1 t0 image omitted health
  t0=$(now)
  mkdir -p "$d"
  chmod 700 "$d"
  rm -f -- "$d/record.txt" || die "$app: cannot invalidate the previous dump record"
  if [ "$SOURCE_STOPPED" = 0 ]; then
    if [ "$app" = qbitwebui ]; then
      dump_docker exec qbitwebui wget -q --spider http://127.0.0.1:3000/ >/dev/null || die "$app: the original does not answer its healthcheck request"
    else
      health=$(dump_docker exec "$app" curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/) &&
        [ "$health" = 200 ] || die "$app: the original does not answer its healthcheck request"
    fi
  fi
  log "$app: carried files (read-only sudo tar; hash and size-and-mtime lists compared before and after)"
  fetch_files "$app" "$d/files.tar" || die "$app: no unchanged copy after $ATTEMPTS attempts; run dump again"
  summarize "$app" "$d/files.tar" "$d/summary.txt"
  case $app in
    qbittorrent)
      [ "$(kv torrents "$d/summary.txt")" = "$(kv torrent_files "$d/summary.txt")" ] || die "$app: a .fastresume file has no .torrent beside it"
      # A dry run of the hold: fails when a .fastresume file does not re-encode to the same bytes.
      echo "hold_would_change=$(bt hold "$d/files.tar" /dev/null)" >>"$d/summary.txt"
      ;;
    *) grep -qx 'integrity=ok' "$d/summary.txt" || die "$app: integrity_check on the copy did not say ok" ;;
  esac
  sel "$app"
  # What stays behind on docker-host, as counts.
  # shellcheck disable=SC2016
  omitted=$(src_framed sudo -n bash -o pipefail -c 'cd "$1" || exit 1; shift
    counts() {
      local files mib
      files=$(find "$1" -type f | wc -l) && mib=$(du -sm "$1" | cut -f1) || return 1
      printf "%s files=%s mib=%s\n" "$2" "$files" "$mib"
    }
    counts . volume || exit 1
    for e in "$@"; do
      if [ -e "$e" ]; then counts "$e" "$e" || exit 1; else printf "%s absent\n" "$e" || exit 1; fi
    done
    printf "%s\n" .complete' _ "$(src_dir "$app")" "${NOT[@]}") || die "$app: cannot read omitted-file counts"
  awk -v paths="volume ${NOT[*]}" 'BEGIN {n=split(paths, names)}
      NR <= n && $1 == names[NR] && ($0 ~ /^[^ ]+ files=[0-9]+ mib=[0-9]+$/ || (NR > 1 && $0 ~ /^[^ ]+ absent$/)) {next}
      {bad=1} END {exit (bad || NR != n)}' <<<"$omitted" || die "$app: cannot read omitted-file counts"
  printf '%s\n' "$omitted" >"$d/not-carried.txt"
  image=$(dump_docker inspect "$app" --format '{{.Config.Image}}') && [ -n "$image" ] || die "$app: cannot read the source image"
  {
    echo "dumped_at=$(date -u +%FT%TZ)"
    echo "image=$image"
    echo "attempts=$ATTEMPTS"
    echo "files.tar.sha256=$(sha <"$d/files.tar")"
    echo "files.sha.sha256=$(sha <"$d/files.sha")"
    echo "summary.sha256=$(sha <"$d/summary.txt")"
    echo "files.count=$(wc -l <"$d/files.sha" | tr -d ' ')"
    echo "files.bytes=$(wc -c <"$d/files.tar" | tr -d ' ')"
  } >"$d/record.txt"
  chmod 600 "$d"/*
  log "$app: dumped in $(($(now) - t0)) s ($ATTEMPTS attempt(s)); $(grep -E '^(image|files.count|files.bytes)=' "$d/record.txt" | sed -E 's/@sha256:([0-9a-f]{12})[0-9a-f]*/@\1/' | tr '\n' ' ')"
}

cmd_dump() {
  local dir=${1:-} app
  [ -n "$dir" ] || usage
  need ssh sqlite3 shasum tar python3
  safety_flags
  mkdir -p "$dir"
  chmod 700 "$dir"
  # A default rerun must not leave the marker from an earlier cold dump.
  rm -f -- "$dir/record.txt" || die 'cannot invalidate the previous dump record'
  for app in $APPS; do dump_app "$app" "$dir"; done
}

# Stage the per-app directories together, with one before/after guard over
# exactly the selected originals. The shared cold marker is at the dump root.
run_dump() {
  local dir=${1:-} app
  set --
  if [ "$SOURCE_STOPPED" = 1 ]; then
    for app in $APPS; do set -- "$@" "exited:$app"; done
    [ "$#" -gt 0 ] || die 'cold dump requires at least one app'
  fi
  source_dump cmd_dump "$dir" "$@"
}

have_dump() {
  local dir=$1 app f
  for app in $APPS; do
    for f in files.tar files.sha record.txt summary.txt; do
      [ -f "$dir/$app/$f" ] || die "no complete dump for $app in $dir ($f is missing; run dump first)"
    done
  done
}

# ---------------------------------------------------------------- restore
PREP=
STOPPED=
restore_state() {
  trap - EXIT
  set +e
  local app
  [ -z "$PREP" ] || rm -rf "$PREP"
  for app in $STOPPED; do
    timeout 240 kubectl delete pod "$app-restore" -n "$NS" --ignore-not-found --wait=true >/dev/null 2>&1
  done
  log "resuming Flux and starting: $STOPPED"
  flux_resume "$KS"
  for app in $STOPPED; do timeout 30 kubectl scale "deploy/$app" -n "$NS" --replicas=1 >/dev/null; done
  for app in $STOPPED; do timeout 330 kubectl rollout status "deploy/$app" -n "$NS" --timeout=300s >&2; done
}

# vol_hashes <pod> <dir>: "sha256  path" of every file under the directory, sorted.
vol_hashes() {
  # shellcheck disable=SC2016  # expanded in the pod
  timeout 240 kubectl exec -n "$NS" "$1" -- sh -c 'cd "$1" && find . -type f -exec sha256sum {} +' _ "$2" | sed 's#  \./#  #' | LC_ALL=C sort
}

# ship_tar <app> <dump dir of the app> <out tar>: what restore puts on the volume. qBittorrent
# with the hold: every torrent marked stopped. qbitwebui: one self-contained database file (the
# -wal folded in on this machine) and .salt. Otherwise the dumped tar.
ship_tar() (
  local app=$1 d=$2 out=$3 w
  case $app in
    qbittorrent)
      if [ "$HOLD_TORRENTS" = 1 ]; then bt hold "$d/files.tar" "$out" >/dev/null; else cp "$d/files.tar" "$out"; fi
      ;;
    qbitwebui)
      w=$(mktemp -d)
      trap 'rm -rf "$w"' EXIT
      chmod 700 "$w"
      tar -C "$w" -xf "$d/files.tar"
      [ -f "$w/qbitwebui.db-wal" ] || : >"$w/qbitwebui.db-wal"
      sqlite3 "$w/qbitwebui.db" 'PRAGMA wal_checkpoint(TRUNCATE);' >/dev/null
      [ "$(sqlite3 "$w/qbitwebui.db" 'PRAGMA integrity_check;')" = ok ] || die "qbitwebui: integrity_check failed after the checkpoint"
      rm -f "$w/qbitwebui.db-wal" "$w/qbitwebui.db-shm"
      COPYFILE_DISABLE=1 tar -C "$w" -cf "$out" qbitwebui.db .salt
      ;;
    *) cp "$d/files.tar" "$out" ;;
  esac
  chmod 600 "$out"
)

restore_app() {
  local app=$1 d=$2/$1 image t0 want mnt
  t0=$(now)
  mnt=$(mount_of "$app")
  ship_tar "$app" "$d" "$PREP/$app.tar"
  if [ "$app" = qbittorrent ] && [ "$HOLD_TORRENTS" = 1 ]; then
    check "restore.qbittorrent.hold.torrents-left-running" 0 "$(($(bt count "$PREP/$app.tar" | sed -n 's/^torrents=//p') - $(bt count "$PREP/$app.tar" | sed -n 's/^stored_stopped=//p')))"
  fi
  tar_hashes "$PREP/$app.tar" >"$PREP/$app.sha"
  want=$(sha <"$PREP/$app.sha")
  image=$(timeout 30 kubectl get "deploy/$app" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')
  timeout 240 kubectl delete pod "$app-restore" -n "$NS" --ignore-not-found --wait=true >/dev/null
  timeout 30 kubectl apply -n "$NS" -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $app-restore
  labels:
    app.kubernetes.io/name: $app-restore
spec:
  automountServiceAccountToken: false
  enableServiceLinks: false
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: $RUN_UID
    runAsGroup: $RUN_UID
    fsGroup: $RUN_UID
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: tar
      image: $image
      command: [sleep, "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: [ALL]
      volumeMounts:
        - name: state
          mountPath: $mnt
  volumes:
    - name: state
      persistentVolumeClaim:
        claimName: $(claim_of "$app")
EOF
  timeout 200 kubectl wait --for=condition=Ready "pod/$app-restore" -n "$NS" --timeout=180s >/dev/null
  timeout 240 kubectl exec -n "$NS" "$app-restore" -- find "$mnt" -mindepth 1 -delete
  timeout 240 kubectl exec -i -n "$NS" "$app-restore" -- tar -C "$mnt" -o -xf - <"$PREP/$app.tar"
  check "restore.$app.volume-hash-list($(wc -l <"$PREP/$app.sha" | tr -d ' ') files)" "$want" "$(vol_hashes "$app-restore" "$mnt" | sha)"
  check "restore.$app.files-not-owned-by-$RUN_UID" 0 "$(timeout 240 kubectl exec -n "$NS" "$app-restore" -- find "$mnt" -mindepth 1 ! -user "$RUN_UID" | wc -l | tr -d ' ')"
  rm -f "$PREP/$app.tar" "$PREP/$app.sha"
  timeout 240 kubectl delete pod "$app-restore" -n "$NS" --wait=true >/dev/null
  log "$app: restored in $(($(now) - t0)) s"
}

cmd_restore() {
  local dir=${1:-} app resources
  [ -n "$dir" ] || usage
  have_dump "$dir"
  need kubectl timeout sqlite3 tar shasum python3
  safety_flags
  # Fail closed if discovery or listing fails. Never treat an API failure as a safe cluster.
  resources=$(timeout 30 kubectl get ciliumnetworkpolicy,service -n "$NS" -o name 2>/dev/null) ||
    die "cannot check for cutover resources in $NS; refusing to restore"
  if grep -q -E '/(qbittorrent|sabnzbd)-egress-internet$|/qbittorrent-(from-)?peers$' <<<"$resources"; then
    die "a cutover policy or the peers Service of the download clients is applied in $NS: the copies would reach trackers and Usenet servers. Remove it first."
  fi
  FAILS=0
  for app in $APPS; do
    check "dump.$app.files.tar-sha256" "$(kv files.tar.sha256 "$dir/$app/record.txt")" "$(sha <"$dir/$app/files.tar")"
    check "dump.$app.summary-sha256" "$(kv summary.sha256 "$dir/$app/record.txt")" "$(sha <"$dir/$app/summary.txt")"
  done
  [ "$FAILS" = 0 ] || die "a dump file does not match its record"
  [ "$HOLD_TORRENTS" = 1 ] || log "HOLD_TORRENTS=0: the torrents are restored as dumped (cutover only, after the original is stopped)"
  PREP=$(mktemp -d)
  chmod 700 "$PREP"
  trap restore_state EXIT
  log "suspending Flux Kustomization $KS and stopping: $APPS"
  flux_suspend "$KS"
  STOPPED=$APPS
  for app in $APPS; do timeout 30 kubectl scale "deploy/$app" -n "$NS" --replicas=0 >/dev/null; done
  for app in $APPS; do timeout 200 kubectl wait --for=delete pod -l "app.kubernetes.io/name=$app" -n "$NS" --timeout=180s >/dev/null; done
  for app in $APPS; do restore_app "$app" "$dir"; done
  if [ "$FAILS" -gt 0 ]; then die "restore: $FAILS check(s) FAILED"; fi
  log "restore finished; the apps start when the trap scales them back up"
}

# ---------------------------------------------------------------- sample (dev only)
# The dev cluster cannot reach TrueNAS. This puts into the stand-in what the clients need to
# look as they do on prod: the files of a few of the smallest torrents at the paths the dump
# stores (so that qBittorrent finds them complete), and SABnzbd's complete/ and incomplete/
# folders. `arrs.sh sample` empties the whole stand-in: run this again after it.
SAMPLE_CLEAN=0
sample_cleanup() {
  trap - EXIT
  set +e
  if [ "$SAMPLE_CLEAN" = 1 ]; then
    timeout 180 kubectl delete namespace "$SAMPLE_NS" --ignore-not-found --wait=true >/dev/null 2>&1
  fi
}
# shellcheck disable=SC2016  # a python program
UNTAR_PY='import sys, tarfile
tarfile.open(fileobj=sys.stdin.buffer, mode="r|").extractall(sys.argv[1])'

cmd_sample() {
  local dir=${1:-} image n d files=()
  [ -n "$dir" ] || usage
  d=$dir/qbittorrent
  [ -f "$d/files.tar" ] || die "no qbittorrent dump in $dir (run dump first)"
  need kubectl ssh shasum tar python3
  timeout 30 kubectl get secret dev-ca -n cert-manager >/dev/null 2>&1 || die "refusing to run: this is not the dev cluster (no dev-ca secret)"
  FAILS=0
  trap sample_cleanup EXIT
  bt select "$d/files.tar" "$SAMPLE_COUNT" "$((SAMPLE_MAX_MIB * 1048576))" >"$d/sample.txt"
  chmod 600 "$d/sample.txt"
  [ -s "$d/sample.txt" ] || die "no torrent fits the sample budget of $SAMPLE_MAX_MIB MiB"
  while IFS=$'\t' read -r _ _ n; do files+=("./$n"); done <"$d/sample.txt"
  log "sample: $(cut -f1 "$d/sample.txt" | sort -u | wc -l | tr -d ' ') torrent(s), ${#files[@]} file(s), $(($(awk -F'\t' '{ s += $2 } END { print s }' "$d/sample.txt") / 1048576)) MiB"
  # shellcheck disable=SC2016  # expanded by the remote shell
  src_get sudo -n sh -c 'cd "$1" && shift && sha256sum "$@"' _ "$SRC_TORRENTS" "${files[@]}" 2>/dev/null | LC_ALL=C sort >"$d/sample-source-hashes.txt"
  chmod 600 "$d/sample-source-hashes.txt"
  check sample.source-files-read "${#files[@]}" "$(wc -l <"$d/sample-source-hashes.txt" | tr -d ' ')"
  image=$(timeout 30 kubectl get deploy/qbittorrent -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')
  SAMPLE_CLEAN=1
  timeout 180 kubectl delete namespace "$SAMPLE_NS" --ignore-not-found --wait=true >/dev/null
  # A short-lived privileged namespace: the dev volumes are root-owned hostPaths.
  timeout 30 kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $SAMPLE_NS
  labels:
    pod-security.kubernetes.io/enforce: privileged
EOF
  for n in $(seq 1 30); do timeout 30 kubectl get sa default -n "$SAMPLE_NS" >/dev/null 2>&1 && break; sleep 1; done
  timeout 30 kubectl apply -f - >/dev/null 2>&1 <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: sample
  namespace: $SAMPLE_NS
spec:
  automountServiceAccountToken: false
  enableServiceLinks: false
  restartPolicy: Never
  securityContext:
    runAsUser: 0
  containers:
    - name: sh
      image: $image
      command: [sleep, "3600"]
      volumeMounts:
        - {name: media, mountPath: /data}
  volumes:
    - name: media
      hostPath: {path: $DEV_HOSTPATH, type: DirectoryOrCreate}
EOF
  timeout 260 kubectl wait --for=condition=Ready pod/sample -n "$SAMPLE_NS" --timeout=240s >/dev/null
  timeout 240 kubectl exec -n "$SAMPLE_NS" sample -- sh -c 'mkdir -p /data/torrents /data/usenet && find /data/torrents /data/usenet -mindepth 1 -delete && mkdir /data/usenet/complete /data/usenet/incomplete'
  # One read-only tar stream from the source into the stand-in; names stay off both screens.
  src_run sudo -n tar -C "$SRC_TORRENTS" -cf - "${files[@]}" 2>/dev/null |
    timeout 240 kubectl exec -i -n "$SAMPLE_NS" sample -- python3 -c "$UNTAR_PY" /data/torrents
  timeout 240 kubectl exec -n "$SAMPLE_NS" sample -- chown -R "$RUN_UID:$RUN_UID" /data/torrents /data/usenet
  # shellcheck disable=SC2016  # expanded in the pod
  timeout 240 kubectl exec -n "$SAMPLE_NS" sample -- sh -c 'cd /data/torrents && sha256sum "$@"' _ "${files[@]}" 2>/dev/null | LC_ALL=C sort >"$d/sample-hashes.txt"
  chmod 600 "$d/sample-hashes.txt"
  check "sample.files-in-the-stand-in-equal-the-source(${#files[@]} files)" "$(sha <"$d/sample-source-hashes.txt")" "$(sha <"$d/sample-hashes.txt")"
  check sample.files-in-the-stand-in "${#files[@]}" "$(timeout 240 kubectl exec -n "$SAMPLE_NS" sample -- sh -c 'find /data/torrents /data/usenet -type f | wc -l' | tr -d ' ')"
  check sample.usenet-folders "2" "$(timeout 240 kubectl exec -n "$SAMPLE_NS" sample -- sh -c 'ls -d /data/usenet/complete /data/usenet/incomplete 2>/dev/null | wc -l' | tr -d ' ')"
  if [ "$FAILS" -gt 0 ]; then die "sample: $FAILS check(s) FAILED"; fi
  # qBittorrent and SABnzbd look at their folders when they start.
  timeout 240 kubectl delete pod -n "$NS" -l 'app.kubernetes.io/name in (qbittorrent, sabnzbd)' --wait=true >/dev/null
  timeout 330 kubectl rollout status deploy/qbittorrent -n "$NS" --timeout=300s >&2
  timeout 330 kubectl rollout status deploy/sabnzbd -n "$NS" --timeout=300s >&2
  log "sample finished; qBittorrent and SABnzbd restarted"
}

# ---------------------------------------------------------------- dev-keys (dev only)
# qbitwebui decrypts its stored logins with ENCRYPTION_KEY and .salt. The dev secret store is
# fake, so the original's key goes into flux-system/dev-secret-overrides (kubernetes/README.md).
# The key is read from the original container's environment and is never printed.
src_key() {
  # shellcheck disable=SC2016  # a Go template and a remote shell script
  src_get sh -c 'docker inspect qbitwebui --format "{{range .Config.Env}}{{println .}}{{end}}" | sed -n "s/^ENCRYPTION_KEY=//p"'
}
cmd_dev_keys() {
  local k n want
  need kubectl ssh shasum
  timeout 30 kubectl get secret dev-ca -n cert-manager >/dev/null 2>&1 || die "refusing to run: this is not the dev cluster (no dev-ca secret)"
  k=$(src_key | tr -d '\r\n')
  [[ $k =~ ^[A-Za-z0-9+/=_.-]{32,}$ ]] || die "the key read from the original is shorter than 32 characters or has a character outside A-Z a-z 0-9 + / = _ . -"
  if timeout 30 kubectl get secret dev-secret-overrides -n flux-system >/dev/null 2>&1; then
    printf '{"stringData":{"QBITWEBUI_ENCRYPTION_KEY":"%s"}}' "$k" |
      timeout 30 kubectl patch secret dev-secret-overrides -n flux-system --type merge --patch-file /dev/stdin >/dev/null
  else
    printf '{"apiVersion":"v1","kind":"Secret","metadata":{"name":"dev-secret-overrides","namespace":"flux-system"},"stringData":{"QBITWEBUI_ENCRYPTION_KEY":"%s"}}' "$k" |
      timeout 30 kubectl create -f - >/dev/null
  fi
  want=$(printf '%s' "$k" | h16)
  k=
  timeout 30 kubectl annotate kustomization infra-configs -n flux-system "reconcile.fluxcd.io/requestedAt=$(date +%s)" --overwrite >/dev/null
  for n in $(seq 1 48); do
    timeout 30 kubectl annotate externalsecret qbitwebui -n "$NS" "force-sync=$(date +%s)" --overwrite >/dev/null 2>&1 || true
    sleep 5
    [ "$(timeout 30 kubectl get secret qbitwebui -n "$NS" -o jsonpath='{.data.ENCRYPTION_KEY}' 2>/dev/null | base64 -d | h16)" = "$want" ] && break
  done
  [ "$(timeout 30 kubectl get secret qbitwebui -n "$NS" -o jsonpath='{.data.ENCRYPTION_KEY}' | base64 -d | h16)" = "$want" ] || die "the Secret $NS/qbitwebui never took the new key"
  timeout 240 kubectl delete pod -l app.kubernetes.io/name=qbitwebui -n "$NS" --wait=true >/dev/null
  timeout 330 kubectl rollout status deploy/qbitwebui -n "$NS" --timeout=300s >&2
  log "dev key in place after $((n * 5)) s; qbitwebui restarted"
}

# ---------------------------------------------------------------- verify
VERIFY_RESULT=0
verify_cleanup() {
  local status=$?
  trap - EXIT
  set +e
  [ -z "$WORK" ] || rm -rf "$WORK"
  # source_verify reports an abort in cold mode; its live path does not.
  if [ "$SOURCE_STOPPED" != 1 ] && [ "$VERIFY_RESULT" = 0 ]; then
    printf 'RESULT: verify aborted (exit=%s; %s check(s) FAILED before abort)\n' "$status" "$FAILS"
  fi
}

# Compare full values; shorten digests only in the display.
check() {
  local name=$1 expected=$2 actual=$3 result=PASS
  if [ "$expected" != "$actual" ]; then
    result=FAIL
    FAILS=$((FAILS + 1))
  fi
  printf '%s %-34s expected=%s actual=%s\n' "$result" "$name" \
    "$(sed -E 's/([0-9a-f]{12})[0-9a-f]{4,}/\1/g' <<<"$expected")" \
    "$(sed -E 's/([0-9a-f]{12})[0-9a-f]{4,}/\1/g' <<<"$actual")"
}

gw_code() { gw_curl -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || true; }
gw_body() { gw_curl "$@" 2>/dev/null || true; }
gw_wait() { # <path that answers 200>
  local n
  for n in $(seq 1 60); do
    [ "$(gw_code "https://$GW_HOST$1")" = 200 ] && return 0
    sleep 5
  done
  return 1
}
# arr_route <arr> <client> <path>: use the same curl in the caller for a local control
# and the route under test. Only a timeout without a connection to a resolved name counts
# as closed; a failed exec, missing curl, bad DNS or a dead local control must fail verify.
arr_route() {
  local arr=$1 port
  case $arr in radarr) port=7878 ;; sonarr) port=8989 ;; lidarr) port=8686 ;; esac
  # shellcheck disable=SC2016  # the pod's shell expands these arguments
  timeout 25 kubectl exec -n "$NS" "deploy/$arr" -- sh -c '
    probe() {
      rc=0
      result=$(curl -q -s --noproxy "*" --connect-timeout 4 --max-time 5 -o /dev/null -w "%{http_code}:%{num_connects}" "$1") || rc=$?
      printf "%s:%s" "$result" "$rc"
    }
    if [ "$(probe "http://127.0.0.1:$1/ping")" != 200:1:0 ]; then
      echo control-failed
    elif ! getent hosts "$2" >/dev/null; then
      echo dns-failed
    else
      result=$(probe "http://$2:8080$3")
      case $result in
        000:0:28) echo closed ;;
        [1-5][0-9][0-9]:1:0) echo "${result%%:*}" ;;
        *) echo probe-failed ;;
      esac
    fi
  ' sh "$port" "$2" "$3" 2>/dev/null || echo exec-failed
}

check_arr_routes() {
  local client=$1 path=$2 status=$3 want='closed closed closed'
  if [ "$VERIFY_ROUTES" = 1 ]; then want="$status $status $status"; fi
  check "$client.net.from-radarr-sonarr-lidarr" "$want" \
    "$(arr_route radarr "$client" "$path") $(arr_route sonarr "$client" "$path") $(arr_route lidarr "$client" "$path")"
}

# pod_curl <deployment> <curl args...>: the HTTP status from the pod's own curl (000 = no
# connection).
pod_curl() { timeout 240 kubectl exec -n "$NS" "deploy/$1" -- curl -s -o /dev/null -m 5 -w '%{http_code}' "${@:2}" 2>/dev/null || true; }
pod_sh() { timeout 240 kubectl exec -n "$NS" "deploy/$1" -- sh -c "$2" 2>/dev/null || true; }
sumcount() { sed -n "s/^count\\.$2=//p" "$1"; }
sumsha() { sed -n "s/^sha\\.$2=//p" "$1"; }
ready() { timeout 30 kubectl get "deploy/$1" -n "$NS" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true; }

# copy_files <app> <out>: "sha256  path" of the carried files on the running copy's volume.
copy_files() {
  local find
  case $1 in
    qbittorrent) find='find qBittorrent -path qBittorrent/logs -prune -o -type f ! -name lockfile -exec sha256sum {} +' ;;
    sabnzbd) find='find sabnzbd.ini admin nzb-backup -type f -exec sha256sum {} +' ;;
    qbitwebui) find='sha256sum .salt' ;;
  esac
  pod_sh "$1" "cd $(mount_of "$1") && $find" | LC_ALL=C sort >"$2"
}
# fetch_copy_db <app> <tar>: the copy's database files from the running pod, accepted when
# their size and mtime are the same before and after the stream and no rollback journal is
# open. Sets COPY_TRIES.
fetch_copy_db() {
  local app=$1 out=$2 before after n mnt members
  mnt=$(mount_of "$app")
  members=$(db_members "$app")
  for n in 1 2 3 4 5 6; do
    COPY_TRIES=$n
    before=$(pod_sh "$app" "cd $mnt && for f in $members admin/history1.db-journal; do [ -e \$f ] && stat -c '%n %s %Y' \$f; done; true")
    timeout 240 kubectl exec -n "$NS" "deploy/$app" -- sh -c "cd $mnt && l= && for f in $members; do [ -e \$f ] && l=\"\$l \$f\"; done; tar -cf - \$l" >"$out" 2>/dev/null || true
    after=$(pod_sh "$app" "cd $mnt && for f in $members admin/history1.db-journal; do [ -e \$f ] && stat -c '%n %s %Y' \$f; done; true")
    if [ -n "$before" ] && [ "$before" = "$after" ] && ! grep -q journal <<<"$before"; then return 0; fi
    sleep 3
  done
  return 1
}
# stable_tables <dump summary> <copy summary> <volatile table list>: sets BAD, VOL and NT.
stable_tables() {
  local t
  BAD=
  VOL=
  NT=0
  while read -r t; do
    case " $3 " in
      *" $t "*) VOL="$VOL $t=$(sumcount "$1" "$t")->$(sumcount "$2" "$t")" ;;
      *)
        NT=$((NT + 1))
        if [ "$(sumcount "$1" "$t") $(sumsha "$1" "$t")" != "$(sumcount "$2" "$t") $(sumsha "$2" "$t")" ]; then BAD="$BAD $t"; fi
        ;;
    esac
  done < <(grep '^count\.' "$1" | sed 's/^count\.//; s/=.*//')
}

# QBW_JS runs inside the qbitwebui pod with the app's own runtime and modules (bun run -). It
# opens the app's database read-only, decrypts the stored qBittorrent login and Prowlarr key
# with the app's crypto module (ENCRYPTION_KEY and .salt), and prints summaries only.
QBW_JS=$(cat <<'JS'
import { Database } from "bun:sqlite";
import { decrypt } from "/app/src/server/utils/crypto.ts";
const out = (k, v) => console.log(k + "=" + v);
const reach = async (url) => {
  try {
    const r = await fetch(url, { signal: AbortSignal.timeout(5000), redirect: "manual" });
    return String(r.status);
  } catch (e) {
    return "blocked";
  }
};
const db = new Database(process.env.DATABASE_PATH || "/data/qbitwebui.db", { readonly: true });
const inst = db.query("select url, qbt_username, qbt_password_encrypted from instances order by id limit 1").get();
const integ = db.query("select url, api_key_encrypted from integrations where type = 'prowlarr' order by id limit 1").get();
const st = db.query("select count(*) as n, coalesce(max(timestamp), 0) as m from transfer_stats").get();
db.close();
out("stats", st.n + " " + st.m);
if (process.env.STATS_ONLY) process.exit(0);
try {
  const res = await fetch(inst.url + "/api/v2/auth/login", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ username: inst.qbt_username, password: decrypt(inst.qbt_password_encrypted) }),
    signal: AbortSignal.timeout(15000),
  });
  const cookie = (res.headers.get("set-cookie") || "").split(";")[0];
  // What qbitwebui's own login accepts (src/server/utils/qbt.ts): 204, or 200 with the body "Ok.".
  const body = await res.text();
  out("qbt.login", (res.ok && (res.status === 204 || body.trim() === "Ok.") ? "accepted" : "refused") + " " + (cookie ? "cookie" : "no-cookie"));
  const get = (p) => fetch(inst.url + p, { headers: { Cookie: cookie }, signal: AbortSignal.timeout(30000) });
  out("qbt.version", (await (await get("/api/v2/app/version")).text()).trim());
  const ts = await (await get("/api/v2/torrents/info")).json();
  const states = {};
  for (const t of ts) states[t.state] = (states[t.state] || 0) + 1;
  out("qbt.torrents", ts.length);
  out("qbt.states", Object.keys(states).sort().map((k) => k + ":" + states[k]).join(","));
  const still = ts.filter((t) => t.state.startsWith("stopped") || t.state === "missingFiles" || t.state === "error").length;
  out("qbt.stopped", still);
  out("qbt.running", ts.length - still);
  out("qbt.hashes", new Bun.CryptoHasher("sha256").update(ts.map((t) => t.hash).sort().join("\n")).digest("hex").slice(0, 16));
  const want = (process.env.SAMPLE || "").split(" ").filter(Boolean);
  out("qbt.sample", want.map((h) => { const t = ts.find((x) => x.hash === h); return t ? t.state + ":" + t.progress : "absent"; }).join(","));
  const tr = await (await get("/api/v2/transfer/info")).json();
  out("qbt.transfer", tr.connection_status + " up=" + tr.up_info_speed + " dl=" + tr.dl_info_speed + " dht=" + tr.dht_nodes);
  const pr = await (await get("/api/v2/app/preferences")).json();
  out("qbt.prefs", [pr.save_path, pr.listen_port].join(" "));
  out("qbt.categories", Object.keys(await (await get("/api/v2/torrents/categories")).json()).length);
  await fetch(inst.url + "/api/v2/auth/logout", { method: "POST", headers: { Cookie: cookie }, signal: AbortSignal.timeout(15000) });
} catch (e) {
  out("qbt.error", e.name);
}
try {
  const r = await fetch(integ.url + "/api/v1/system/status", { headers: { "X-Api-Key": decrypt(integ.api_key_encrypted) }, signal: AbortSignal.timeout(15000) });
  const j = r.ok ? await r.json() : {};
  out("prowlarr", r.status + " " + (j.appName || "") + " " + (j.version || ""));
} catch (e) {
  out("prowlarr", "error " + e.name);
}
out("net.internet", await reach("https://1.1.1.1/"));
out("net.apiserver", await reach("https://kubernetes.default.svc/version"));
out("net.sabnzbd", await reach("http://sabnzbd:8080/api?mode=version"));
out("net.prowlarr-direct", await reach("http://prowlarr:9696/ping"));
if (process.env.ORIG) out("net.original", await reach("https://" + process.env.ORIG + "/"));
JS
)
qbw_js() { timeout 240 kubectl exec -i -n "$NS" deploy/qbitwebui -- env "$@" bun run - <<<"$QBW_JS" 2>/dev/null || true; }

# SAB_PY runs inside the SABnzbd pod with the image's python. It reads the API key from
# sabnzbd.ini, sends it in POST bodies to 127.0.0.1 and prints summaries only.
SAB_PY=$(cat <<'PY'
import collections, json, urllib.parse, urllib.request
key = ""
for line in open("/config/sabnzbd.ini"):
    if line.startswith("api_key"):
        key = line.split("=", 1)[1].strip()
        break
def call(mode, **kw):
    data = urllib.parse.urlencode(dict(mode=mode, output="json", apikey=key, **kw)).encode()
    return json.load(urllib.request.urlopen("http://127.0.0.1:8080/api", data, timeout=30))
def p(k, v):
    print("%s=%s" % (k, v))
try:
    p("key.length", len(key))
    q = call("queue")["queue"]
    p("queue.paused", q.get("paused"))
    p("queue.slots", q.get("noofslots"))
    p("history", call("history", limit=1)["history"]["noofslots"] + call("history", limit=1, archive=1)["history"]["noofslots"])
    p("categories", len(call("get_cats")["categories"]))
    s = call("fullstatus", skip_dashboard=1)["status"].get("servers", [])
    p("servers", len(s))
    p("connections", sum(x.get("serveractiveconn", 0) for x in s))
    w = collections.Counter(x.get("type") for x in call("warnings")["warnings"])
    p("warnings", ",".join("%s:%d" % (k, w[k]) for k in sorted(w)))
    n = 0
    try:
        for line in open("/config/logs/sabnzbd.log", errors="replace"):
            n += line.count(key)
    except IOError:
        pass
    p("key.in-log", n)
except Exception as e:
    p("error", type(e).__name__)
PY
)

# common <app> <dump dir of the app>: checks every app gets. Returns 1 when the app is not
# running (its other checks are skipped).
common() {
  local app=$1 d=$2 got want mnt
  mnt=$(mount_of "$app")
  echo "## $app"
  check "$app.dump.files.tar-sha256" "$(kv files.tar.sha256 "$d/record.txt")" "$(sha <"$d/files.tar")"
  check "$app.dump.files.sha-sha256" "$(kv files.sha.sha256 "$d/record.txt")" "$(sha <"$d/files.sha")"
  if [ "$(kv files.tar.sha256 "$d/record.txt")" != "$(sha <"$d/files.tar")" ]; then
    echo "INFO the dump of $app does not match its record: its other checks are skipped"
    return 1
  fi
  summarize "$app" "$d/files.tar" "$WORK/$app.dump.sum"
  check "$app.dump.summary-vs-record" "$(grep -v '^hold_would_change=' "$d/summary.txt" | h16)" "$(h16 <"$WORK/$app.dump.sum")"
  got=$(ready "$app")
  check "$app.ready-replicas" 1 "$got"
  if [ "$got" != 1 ]; then
    echo "INFO $app is not running: its other checks are skipped"
    return 1
  fi
  check "$app.route.accepted-at-current-generation" "True True yes" "$(timeout 30 kubectl get httproute "$app" -n "$NS" -o json | jq -r '. as $r | .status.parents[0].conditions as $c | "\($c[] | select(.type == "Accepted") | .status) \($c[] | select(.type == "ResolvedRefs") | .status) \(if ([$c[].observedGeneration] | min) == $r.metadata.generation then "yes" else "no" end)"')"
  check "$app.persistence.state-is-on-its-claim" yes "$(on_claim "$NS" "deploy/$app" "$mnt" "$(claim_of "$app")")"
  check "$app.process.uid-gid" "$RUN_UID:$RUN_UID" "$(pod_sh "$app" 'stat -c %u:%g /proc/1')"
  # shellcheck disable=SC2016  # awk program runs inside the pod
  check "$app.root-filesystem" read-only "$(pod_sh "$app" 'awk '\''$5 == "/" { split($6, o, ","); print o[1] == "ro" ? "read-only" : "writable" }'\'' /proc/self/mountinfo')"
  want=$(kv image "$d/record.txt")
  check "$app.image.copy-equals-original-at-dump" "$want" "$(timeout 30 kubectl get "deploy/$app" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')"
  check "$app.image.original-now-equals-dump" "$want" "$(src_get docker inspect "$app" --format '{{.Config.Image}}')"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    source_check_exited "$app"
  else
    if src_healthy "$app"; then got=yes; else got=no; fi
    check "$app.original-answers-its-healthcheck" yes "$got"
  fi
  GW_HOST=$app.local.elmurphy.com
}
# held_mount <app> <path>: read-only while the hold is on.
held_mount() {
  local opt
  # shellcheck disable=SC2016  # an awk program
  opt=$(pod_sh "$1" "awk -v m=$2 '\$2 == m { split(\$4, o, \",\"); print o[1] }' /proc/mounts")
  if [ "$HOLD_TORRENTS" = 1 ]; then
    check "$1.hold.$2-mount" ro "$opt"
  else
    echo "INFO $1 $2 is mounted $opt (HOLD_TORRENTS=0)"
  fi
}
# net_curl <app>: what a pod with curl can reach.
net_curl() {
  local app=$1 oip
  check "$app.net.to-the-internet-is-blocked(443 80 563)" "000 000 000" "$(pod_curl "$app" https://1.1.1.1/) $(pod_curl "$app" http://1.1.1.1/) $(pod_curl "$app" -k https://1.1.1.1:563/)"
  check "$app.net.to-the-api-server-is-blocked" 000 "$(pod_curl "$app" -k https://kubernetes.default.svc/version)"
  check "$app.net.to-prowlarr-is-blocked" 000 "$(pod_curl "$app" http://prowlarr:9696/ping)"
  oip=$(pod_sh "$app" "getent hosts $GW_HOST" | awk '{ print $1; exit }')
  if [ -n "$oip" ] && [ "$oip" != "$GW_IP" ]; then
    check "$app.net.to-the-original-by-its-dns-address-is-blocked" 000 "$(pod_curl "$app" -k --resolve "$GW_HOST:443:$oip" "https://$GW_HOST/")"
  else
    echo "INFO $GW_HOST resolves to the Gateway or not at all from the pod: no original to stay away from"
  fi
}

verify_qbittorrent() {
  local d=$1/qbittorrent u dsum=$WORK/qbittorrent.dump.sum out n samples want vol exclude
  common qbittorrent "$d" || return 0
  u=https://$GW_HOST
  echo "# qbittorrent: through the Gateway (verified TLS, mode=$MODE), without a login"
  if gw_wait /; then n=yes; else n=no; fi
  check qbittorrent.gw.answers yes "$n"
  check "qbittorrent.gw.without-a-login(root api)" "200 403" "$(gw_code "$u/") $(gw_code "$u/api/v2/app/version")"
  check "qbittorrent.command" "/app/qbittorrent-nox --webui-port=8080 --torrenting-port=25565" "$(pod_sh qbittorrent 'tr "\0" " " </proc/1/cmdline' | sed 's/ $//')"

  echo "# qbittorrent: the volume against the dump (as held when HOLD_TORRENTS=1)"
  ship_tar qbittorrent "$d" "$WORK/qb.tar"
  tar_hashes "$WORK/qb.tar" >"$WORK/qb.want"
  copy_files qbittorrent "$WORK/qb.vol"
  # Two files qBittorrent rewrites by itself at every start: its totals, and its settings file,
  # to which 5.2.4 adds one line (Cookies in [Network]; measured on dev).
  vol='  qBittorrent/(qBittorrent\.conf|qBittorrent-data\.conf)$'
  exclude=$vol
  if [ "$HOLD_TORRENTS" = 0 ]; then exclude="$exclude|  qBittorrent/BT_backup/[^/]+\.fastresume$"; fi
  check "qbittorrent.files.missing-or-different($(grep -c -v -E "$exclude" "$WORK/qb.want") files)" 0 "$(LC_ALL=C comm -23 <(grep -v -E "$exclude" "$WORK/qb.want") "$WORK/qb.vol" | wc -l | tr -d ' ')"
  check qbittorrent.conf.equal-apart-from-the-cookies-line "$(tar -xOf "$d/files.tar" qBittorrent/qBittorrent.conf | grep -v '^Cookies=' | sha)" "$(pod_sh qbittorrent "grep -v '^Cookies=' /config/qBittorrent/qBittorrent.conf | sha256sum | cut -c1-64")"
  echo "INFO qbittorrent files it rewrites by itself that differ from the dump: $(LC_ALL=C comm -23 <(grep -E "$vol" "$WORK/qb.want") "$WORK/qb.vol" | wc -l | tr -d ' ') of 2"
  check qbittorrent.files.added-by-the-copy 0 "$(LC_ALL=C comm -13 "$WORK/qb.want" "$WORK/qb.vol" | cut -c67- | grep -c -v -x -F -f <(cut -c67- "$WORK/qb.want") || true)"
  if [ "$HOLD_TORRENTS" = 1 ]; then
    check qbittorrent.hold.torrents-stored-stopped "$(kv torrents "$dsum")" "$(bt count "$WORK/qb.tar" | sed -n 's/^stored_stopped=//p')"
  else
    # Feed the existing dump to the pod rather than exporting tracker-bearing resume files.
    out=$(timeout 240 kubectl exec -i -n "$NS" deploy/qbittorrent -- python3 -c "$BT_PY" compare-live-resume /config <"$d/files.tar" 2>/dev/null || true)
    check qbittorrent.resume.non-stamped-differences 0 "$(kv different <(printf '%s\n' "$out"))"
    echo "INFO qbittorrent resume runtime stamps: $(kv stamped <(printf '%s\n' "$out"))"
  fi
  rm -f "$WORK/qb.tar"
  held_mount qbittorrent /data/torrents

  if [ -s "$d/sample.txt" ]; then
    echo "# qbittorrent: sampled torrents (dev): the files on the mount against the source and against the piece hashes in the .torrent files"
    samples=$(cut -f1 "$d/sample.txt" | awk '!s[$0]++' | paste -sd' ' -)
    # shellcheck disable=SC2016  # expanded in the pod
    check "qbittorrent.sample.files-equal-the-source($(wc -l <"$d/sample.txt" | tr -d ' ') files)" "$(sha <"$d/sample-source-hashes.txt")" \
      "$(cut -f3 "$d/sample.txt" | sed 's#^#./#' | tr '\n' '\0' | timeout 240 kubectl exec -i -n "$NS" deploy/qbittorrent -- sh -c 'cd /data/torrents && xargs -0 sha256sum' 2>/dev/null | LC_ALL=C sort | sha)"
    want=$(for _ in $samples; do printf 'ok '; done)
    # shellcheck disable=SC2086  # a word list of infohashes
    check "qbittorrent.sample.pieces-match-the-torrent-files" "${want% }" "$(timeout 240 kubectl exec -i -n "$NS" deploy/qbittorrent -- python3 - pieces /config/qBittorrent/BT_backup $samples <<<"$BT_PY" 2>/dev/null | paste -sd' ' -)"
  else
    samples=
    echo "INFO qbittorrent: no sample in the dump directory (sample is for dev)"
  fi

  echo "# qbittorrent: its API, read with the login qbitwebui stores (decrypted in the qbitwebui pod by the app's own code)"
  if [ "$(ready qbitwebui)" = 1 ]; then
    out=$(qbw_js "SAMPLE=$samples")
    check qbittorrent.api.login-stored-by-qbitwebui "accepted cookie" "$(kv qbt.login <(echo "$out"))"
    check qbittorrent.api.version "v$(sed -E 's/.*qbittorrent:([0-9.]+)_.*/\1/' <<<"$(kv image "$d/record.txt")")" "$(kv qbt.version <(echo "$out"))"
    check "qbittorrent.api.torrents(count infohashes)" "$(kv torrents "$dsum") $(kv hashes "$dsum")" "$(kv qbt.torrents <(echo "$out")) $(kv qbt.hashes <(echo "$out"))"
    want=$(tar -xOf "$d/files.tar" qBittorrent/qBittorrent.conf | awk -F= '$1 == "Session\\DefaultSavePath" { p = $2 } $1 == "Session\\Port" { q = $2 } END { print p, q }')
    check "qbittorrent.api.settings(save path, port)" equal "$(if [ "$want" = "$(kv qbt.prefs <(echo "$out"))" ]; then echo equal; else echo different; fi)"
    check qbittorrent.api.categories "$(tar -xOf "$d/files.tar" qBittorrent/categories.json | jq 'length')" "$(kv qbt.categories <(echo "$out"))"
    if [ "$HOLD_TORRENTS" = 1 ]; then
      check qbittorrent.hold.torrents-not-stopped 0 "$(kv qbt.running <(echo "$out"))"
      if [ -n "$samples" ]; then
        want=$(for _ in $samples; do printf 'stoppedUP:1,'; done)
        check qbittorrent.hold.sample-torrents-complete-and-stopped "${want%,}" "$(kv qbt.sample <(echo "$out"))"
      fi
    else
      check qbittorrent.torrents-stopped-as-in-the-dump "$(kv stored_stopped "$dsum")" "$(grep -o 'stopped[A-Za-z]*:[0-9]*' <<<"$(kv qbt.states <(echo "$out"))" | awk -F: '{ s += $2 } END { print s + 0 }')"
    fi
    echo "INFO qbittorrent states: $(kv qbt.states <(echo "$out")); transfer: $(kv qbt.transfer <(echo "$out"))"
  else
    echo "INFO qbitwebui is not running: qBittorrent's API is not read"
  fi

  echo "# qbittorrent: what the pod and its callers can reach (000 = no connection)"
  net_curl qbittorrent
  check_arr_routes qbittorrent /api/v2/app/version 403
  check qbittorrent.net.from-prowlarr-is-blocked 000 "$(pod_curl prowlarr http://qbittorrent:8080/api/v2/app/version)"
  check qbittorrent.net.from-sabnzbd-is-blocked 000 "$(pod_curl sabnzbd http://qbittorrent:8080/api/v2/app/version)"
  echo "INFO qbittorrent log (count by fixed phrase): $(pod_sh qbittorrent "grep -oiE 'missing files|fast resume rejected|Restored torrent|Read-only file system|File error alert|WebAPI login failure' /config/qBittorrent/logs/qbittorrent.log | sort | uniq -c | tr -s ' ' | tr '\n' ';'")"
  rm -f "$WORK/qb.want" "$WORK/qb.vol"
}

verify_sabnzbd() {
  local d=$1/sabnzbd u dsum=$WORK/sabnzbd.dump.sum csum=$WORK/sabnzbd.copy.sum out n vol
  # Files SABnzbd rewrites by itself: the history database is compacted at every start (same
  # rows, compared by table below), and the queue and the totals are saved at shutdown.
  vol='  (admin/history1\.db|admin/queue10\.sab|admin/totals10\.sab)$'
  common sabnzbd "$d" || return 0
  u=https://$GW_HOST
  echo "# sabnzbd: through the Gateway (verified TLS, mode=$MODE), without a key"
  if gw_wait '/api?mode=version'; then n=yes; else n=no; fi
  check sabnzbd.gw.answers yes "$n"
  check "sabnzbd.gw.version" "$(sed -E 's/.*sabnzbd:([0-9.]+)-.*/\1/' <<<"$(kv image "$d/record.txt")")" "$(gw_body "$u/api?mode=version&output=json" | jq -r .version 2>/dev/null || true)"
  check "sabnzbd.gw.without-a-key(root queue)" "200 403" "$(gw_code -L "$u/") $(gw_code "$u/api?mode=queue&output=json")"
  check "sabnzbd.gw.public-host-name-is-accepted" yes "$(if [ "$(gw_body "$u/api?mode=queue" | tr -d '\r\n')" = 'API Key Required' ]; then echo yes; else echo no; fi)"

  echo "# sabnzbd: the volume against the dump"
  copy_files sabnzbd "$WORK/sab.vol"
  check "sabnzbd.files.missing-or-different($(grep -c -v -E "$vol" "$d/files.sha") files)" 0 "$(LC_ALL=C comm -23 <(grep -v -E "$vol" "$d/files.sha") "$WORK/sab.vol" | wc -l | tr -d ' ')"
  check sabnzbd.files.added-by-the-copy 0 "$(LC_ALL=C comm -13 "$d/files.sha" "$WORK/sab.vol" | cut -c67- | grep -c -v -x -F -f <(cut -c67- "$d/files.sha") || true)"
  check sabnzbd.ini-sha256 "$(tar -xOf "$d/files.tar" sabnzbd.ini | sha)" "$(pod_sh sabnzbd 'sha256sum /config/sabnzbd.ini | cut -c1-64')"
  if fetch_copy_db sabnzbd "$WORK/sab.copy.tar"; then n=yes; else n=no; fi
  check sabnzbd.history.read-with-unchanged-files yes "$n"
  : >"$csum"
  analyze sabnzbd "$WORK/sab.copy.tar" "$csum" 2>/dev/null || true
  rm -f "$WORK/sab.copy.tar"
  check sabnzbd.history.integrity_check ok "$(kv integrity "$csum")"
  stable_tables "$dsum" "$csum" ""
  check "sabnzbd.history.tables-differing($NT tables by count and row hash)" "" "${BAD# }"

  echo "# sabnzbd: its API, read inside the pod with its own key"
  out=$(timeout 240 kubectl exec -i -n "$NS" deploy/sabnzbd -- python3 - <<<"$SAB_PY" 2>/dev/null || true)
  check sabnzbd.api.answers-with-its-key "" "$(kv error <(echo "$out"))"
  check "sabnzbd.api.history-entries" "$(sumcount "$dsum" history)" "$(kv history <(echo "$out"))"
  check "sabnzbd.api.categories-and-servers" "$(ini_subsections "$d/files.tar" categories) $(ini_subsections "$d/files.tar" servers)" "$(kv categories <(echo "$out")) $(kv servers <(echo "$out"))"
  check sabnzbd.api.server-connections 0 "$(kv connections <(echo "$out"))"
  check sabnzbd.log.api-key-in-the-app-log 0 "$(kv key.in-log <(echo "$out"))"
  if [ "$HOLD_TORRENTS" = 1 ]; then
    check sabnzbd.hold.started-with-pause 1 "$(pod_sh sabnzbd 'tr "\0" " " </proc/1/cmdline' | grep -c -- ' --pause' || true)"
    check sabnzbd.hold.downloader-paused True "$(kv queue.paused <(echo "$out"))"
  fi
  held_mount sabnzbd /data/usenet
  echo "INFO sabnzbd queue slots: $(kv queue.slots <(echo "$out")); warnings by type: $(kv warnings <(echo "$out")); files it rewrites by itself that differ from the dump: $(LC_ALL=C comm -23 <(grep -E "$vol" "$d/files.sha") "$WORK/sab.vol" | wc -l | tr -d ' ') of 3"

  echo "# sabnzbd: what the pod and its callers can reach (000 = no connection)"
  net_curl sabnzbd
  check_arr_routes sabnzbd '/api?mode=version' 200
  check sabnzbd.net.from-prowlarr-is-blocked 000 "$(pod_curl prowlarr 'http://sabnzbd:8080/api?mode=version')"
  check sabnzbd.net.from-qbittorrent-is-blocked 000 "$(pod_curl qbittorrent 'http://sabnzbd:8080/api?mode=version')"
  rm -f "$WORK/sab.vol" "$csum"
}

verify_qbitwebui() {
  local d=$1/qbitwebui u dsum=$WORK/qbitwebui.dump.sum csum=$WORK/qbitwebui.copy.sum out n oip max
  common qbitwebui "$d" || return 0
  u=https://$GW_HOST
  echo "# qbitwebui: through the Gateway (verified TLS, mode=$MODE), without a session"
  if gw_wait /api/config; then n=yes; else n=no; fi
  check qbitwebui.gw.answers yes "$n"
  check "qbitwebui.gw.without-a-session(root instances me)" "200 401 401" "$(gw_code "$u/") $(gw_code "$u/api/instances") $(gw_code "$u/api/auth/me")"
  check qbitwebui.gw.config '{"authDisabled":false,"registrationDisabled":true,"filesEnabled":true}' "$(gw_body "$u/api/config" | tr -d ' \n')"

  echo "# qbitwebui: ENCRYPTION_KEY (equality only) and .salt"
  local key_source key_running empty_digest
  # shellcheck disable=SC2016  # a Go template and a remote shell script
  key_source=$(src_get sh -c 'docker inspect qbitwebui --format "{{range .Config.Env}}{{println .}}{{end}}" | sed -n "s/^ENCRYPTION_KEY=//p" | tr -d "\n" | sha256sum | cut -c1-64' 2>/dev/null || true)
  key_running=$(pod_sh qbitwebui 'tr "\0" "\n" </proc/1/environ | sed -n "s/^ENCRYPTION_KEY=//p" | tr -d "\n" | sha256sum | cut -c1-64')
  empty_digest=$(sha </dev/null)
  check qbitwebui.encryption-key.running-process-equals-the-original yes \
    "$(if [ -n "$key_source" ] && [ "$key_source" != "$empty_digest" ] && [ "$key_source" = "$key_running" ]; then echo yes; else echo no; fi)"
  copy_files qbitwebui "$WORK/qbw.vol"
  check qbitwebui.salt-sha256 "$(grep -E '  \.salt$' "$d/files.sha" | cut -c1-64)" "$(cut -c1-64 "$WORK/qbw.vol")"

  echo "# qbitwebui: database, the copy read from the running pod against the dump (both rendered by this machine's sqlite3 in this run)"
  if fetch_copy_db qbitwebui "$WORK/qbw.copy.tar"; then n=yes; else n=no; fi
  check qbitwebui.db.read-with-unchanged-files yes "$n"
  : >"$csum"
  analyze qbitwebui "$WORK/qbw.copy.tar" "$csum" 2>/dev/null || true
  rm -f "$WORK/qbw.copy.tar"
  check qbitwebui.db.integrity_check ok "$(kv integrity "$csum")"
  check qbitwebui.db.table-list "$(grep '^count\.' "$dsum" | cut -d= -f1 | h16)" "$(grep '^count\.' "$csum" | cut -d= -f1 | h16)"
  # transfer_stats grows by one row per instance every five minutes; sessions are logins.
  stable_tables "$dsum" "$csum" "transfer_stats sessions"
  check "qbitwebui.db.stable-tables-differing($NT tables by count and row hash)" "" "${BAD# }"
  echo "INFO qbitwebui tables the app rewrites by itself (rows dump->copy, read in $COPY_TRIES attempt(s)):$VOL"
  if [ "$HOLD_TORRENTS" = 1 ]; then
    check qbitwebui.hold.cross-seed-schedules-enabled 0 "$(kv crossseed.enabled "$csum")"
  fi

  echo "# qbitwebui: its stored logins, used inside the pod by the app's own runtime and crypto module"
  oip=$(pod_sh qbitwebui "getent hosts $GW_HOST" | awk '{ print $1; exit }')
  [ "$oip" != "$GW_IP" ] || oip=
  out=$(qbw_js "ORIG=$oip")
  check qbitwebui.stored-qbittorrent-login-is-accepted "accepted cookie" "$(kv qbt.login <(echo "$out"))"
  check "qbitwebui.stored-prowlarr-key-through-the-gateway" "200 Prowlarr" "$(kv prowlarr <(echo "$out") | cut -d' ' -f1,2)"
  max=$(kv stats.max "$dsum")
  for n in $(seq 1 68); do
    [ "$(qbw_js STATS_ONLY=1 | sed -n 's/^stats=[0-9]* //p')" -gt "$max" ] 2>/dev/null && break
    sleep 5
  done
  check qbitwebui.recorder.wrote-qbittorrent-totals-since-the-restore yes "$(if [ "$(qbw_js STATS_ONLY=1 | sed -n 's/^stats=[0-9]* //p')" -gt "$max" ] 2>/dev/null; then echo yes; else echo no; fi)"
  check qbitwebui.downloads-folder-visible yes "$(pod_sh qbitwebui 'if [ -d /data/torrents ]; then echo yes; else echo no; fi')"
  held_mount qbitwebui /data/torrents

  echo "# qbitwebui: what the pod can reach (the app's own runtime; blocked = no connection)"
  check "qbitwebui.net.blocked(internet api-server sabnzbd prowlarr-direct)" "blocked blocked blocked blocked" "$(kv net.internet <(echo "$out")) $(kv net.apiserver <(echo "$out")) $(kv net.sabnzbd <(echo "$out")) $(kv net.prowlarr-direct <(echo "$out"))"
  if [ -n "$oip" ]; then
    check qbitwebui.net.to-the-original-by-its-dns-address-is-blocked blocked "$(kv net.original <(echo "$out"))"
  else
    echo "INFO $GW_HOST resolves to the Gateway or not at all from the pod: no original to stay away from"
  fi
  check qbitwebui.net.busybox-wget-to-the-internet-is-blocked no "$(pod_sh qbitwebui 'if wget -q -T 5 -O /dev/null https://1.1.1.1/ 2>/dev/null; then echo yes; else echo no; fi')"
  rm -f "$WORK/qbw.vol" "$csum"
}

# verify_arrs_test: opt-in (VERIFY_ROUTES=1). Each of Radarr, Sonarr and Lidarr tests its stored
# download clients (the app's own test: host, login or key, categories). Pass the header to
# the app's curl over stdin inside the pod; the key never leaves it.
verify_arrs_test() {
  local arr a port
  echo "# opt-in: Radarr, Sonarr and Lidarr test their stored download clients (POST downloadclient/testall)"
  for arr in radarr sonarr lidarr; do
    case $arr in radarr) a=v3; port=7878 ;; sonarr) a=v3; port=8989 ;; lidarr) a=v1; port=8686 ;; esac
    # shellcheck disable=SC2016  # the pod's shell expands the port and API version
    check "$arr.stored-download-clients-pass-its-own-test" "true true" "$(timeout 100 kubectl exec -n "$NS" "deploy/$arr" -- sh -c '
      sed -n "s:.*<ApiKey>\(.*\)</ApiKey>.*:X-Api-Key\: \1:p" /config/config.xml |
        curl -fsS --max-time 90 -H @- -X POST "http://127.0.0.1:$1/api/$2/downloadclient/testall"
    ' sh "$port" "$a" 2>/dev/null | jq -r '[.[] | .isValid | tostring] | join(" ")' 2>/dev/null || true)"
  done
}

cmd_verify() {
  local dir=${1:-} app t0 resources
  FAILS=0
  trap verify_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  [ -z "${VERIFY_TEST+x}" ] || die 'VERIFY_TEST has been retired; use VERIFY_ROUTES=1 with routes.yaml enabled'
  case $VERIFY_ROUTES in 0|1) ;; *) die 'VERIFY_ROUTES must be 0 or 1' ;; esac
  [ -n "$dir" ] || usage
  have_dump "$dir"
  need kubectl timeout ssh jq shasum sqlite3 tar awk python3
  safety_flags
  t0=$(now)
  gw_setup qbittorrent.local.elmurphy.com
  echo "flux Kustomization $KS spec.suspend=$(timeout 30 kubectl get ks "$KS" -n flux-system -o jsonpath='{.spec.suspend}'); HOLD_TORRENTS=$HOLD_TORRENTS"
  check namespace.pod-security-enforce restricted "$(timeout 30 kubectl get ns "$NS" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')"
  resources=$(timeout 30 kubectl get ciliumnetworkpolicy,service -n "$NS" -o name 2>/dev/null) ||
    die "cannot check for cutover resources in $NS; refusing to verify"
  check "cutover-only.policies-and-peers-service-applied" 0 "$(grep -c -E '/(qbittorrent|sabnzbd)-egress-internet$|/qbittorrent-(from-)?peers$' <<<"$resources" || true)"
  if [ "$VERIFY_ROUTES" = 1 ]; then verify_arrs_test; fi
  for app in $APPS; do "verify_$app" "$dir"; done
  echo "INFO working set (MiB, kubelet summary API): $(timeout 30 kubectl get --raw "/api/v1/nodes/$(timeout 30 kubectl get pod -n "$NS" -o jsonpath='{.items[0].spec.nodeName}')/proxy/stats/summary" | jq -r --arg ns "$NS" '[.pods[] | select(.podRef.namespace == $ns) | select(.podRef.name | test("^(qbittorrent|sabnzbd|qbitwebui)-")) | "\(.podRef.name | sub("-[0-9a-f]{8,10}-[a-z0-9]{5}$"; "")): \(.memory.workingSetBytes / 1048576 | floor)"] | join(", ")')"
  echo "verify took $(($(now) - t0)) s"
  VERIFY_RESULT=1
  if [ "$FAILS" -gt 0 ]; then echo "RESULT: $FAILS check(s) FAILED"; exit 1; fi
  echo "RESULT: all checks passed"
}

case "${1:-}" in
  dump) shift; run_dump "$@" ;;
  restore) shift; cmd_restore "$@" ;;
  sample) shift; cmd_sample "$@" ;;
  dev-keys) shift; cmd_dev_keys "$@" ;;
  verify)
    shift
    if [ "$SOURCE_STOPPED" = 1 ]; then source_verify cmd_verify "$@"
    else cmd_verify "$@"; fi
    ;;
  *) usage ;;
esac
