#!/usr/bin/env bash
# Jellyfin migration: copy the state from docker-host (read-only), restore it
# into the cluster KUBECONFIG points at, and verify the copy.
#
#   MIGRATE_SOURCE_HOST=user@host jellyfin.sh dump <dir>
#   jellyfin.sh restore <dir>                               # HOLD_TASKS=1 (default) or 0
#   MIGRATE_SOURCE_HOST=user@host jellyfin.sh sample <dir>   # DEV ONLY
#   MIGRATE_SOURCE_HOST=user@host jellyfin.sh verify <dir>   # HOLD_TASKS as given to restore
#
# Which databases are live (12.4, database.xml says Jellyfin-SQLite): the server
# is the only writer of /config/data/jellyfin.db (WAL mode) and the plugins keep
# their own: introskipper/introskipper-v2.db and playback_reporting.db (both seen
# open in /proc/<pid>/fd), streamyfin_plugin.db (small, opened on demand). Left
# behind, because nothing opens them:
#   library.db-wal, library.db-shm   orphans of the pre-10.11 database: no library.db beside them
#   library.db.old (+ -shm, -wal)    the backup the 10.11 migration made (Oct 2025)
#   introskipper/introskipper.db     the plugin's v1 database, replaced by v2
#   introskipper/introskipper-cache.db  a detection cache the v2 plugin does not open
#   introskipper/chromaprints        audio fingerprints (455 MiB), rebuilt by the
#                                    plugin's analysis; the segments themselves are in the v2 database
#   subtitles/                       subtitles extracted from media on demand (cache)
#   log/                             logs of the original
#   jellyfin.db-shm                  SQLite rebuilds the wal-index from the -wal
# Carried: config/, root/ (library definitions), plugins/ (with configurations/),
# metadata/ (images and NFO-less metadata fetched from providers; it cannot be
# fetched again while egress is off), the small state in data/ (ScheduledTasks,
# playlists, attachments, device.txt, splash screen, markers) and the four
# databases above. /cache: everything but transcodes/ (the two provider caches
# and the resized-image cache are cheap to carry and spare the first browse).
#
# Method: nothing is written on the source and nothing is stopped. SQLite files are
# streamed with `sudo tar` and accepted only when size, mtime and SHA-256 of every
# database and -wal were identical before and after the stream (the -shm is left
# out of the comparison: readers change it without changing data). Trees are
# accepted only when the list of (path, size, mtime) was identical before and after.
# Hashes of rendered database rows are never carried between runs: verify recomputes
# the expected hashes from the dumped files in the same run.
#
# DEVIATION (dev copy only, in one place: hold_tasks, called by restore): a library scan on
# a copy that sees only the sample deletes every item whose file is absent (measured: BaseItems
# 26987 -> 9611, AncestorIds 78368 -> 99, MediaStreamInfos 53139 -> 30 after one refresh), and the
# RefreshLibrary task fires 12 h after any start (12.4 IntervalTrigger.cs: later of last end time
# and now+1 min, plus the interval). restore therefore writes an empty trigger list ("[]") to
# config/ScheduledTasks/<task id>.js for every task in the dump's history; the worker reads that
# file instead of the default triggers (12.4 ScheduledTaskWorker.cs LoadTriggerSettings). Manual
# runs still work. At cutover use HOLD_TASKS=0 for restore and verify: the dumped
# trigger files are carried unchanged. Verify still requires a read-only media
# mount in either mode: verify before enabling media writes and internet egress.
# With no dev sample, verify checks the dumped library's file paths on the mounts
# instead of comparing sampled files and streams.
#
# Env: HOLD_TASKS (default 1) see above; SAMPLE_MAX_MIB (default 1300) size budget of `sample`;
# VERIFY_LONG=1 adds the six-minute direct stream to `verify` when there is a sample.
# SOURCE_STOPPED=1: stop jellyfin, without removing it, for dump and verify.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
# shellcheck source-path=SCRIPTDIR
. "$HERE/lib.sh"

NS=jellyfin
KS=jellyfin
DEP=jellyfin
HELPER=jellyfin-restore
SAMPLE_NS=jellyfin-sample
FQDN=jellyfin.local.elmurphy.com
GATEWAY=media
SRC_CONTAINER=jellyfin
SRC_DATA=/var/lib/docker/volumes/jellyfin-data/_data
SRC_CACHE=/var/lib/docker/volumes/jellyfin-cache/_data
SRC_MEDIA=/mnt/data
SRC_MUSIC=/mnt/music
SAMPLE_MAX_MIB=${SAMPLE_MAX_MIB:-1300}
HOLD_TASKS=${HOLD_TASKS:-1}
# Dev only: where the cluster config's hostPath volumes live on the node.
DEV_MEDIA_HOSTPATH=/var/lib/dev-volumes/jellyfin-media
DEV_MUSIC_HOSTPATH=/var/lib/dev-volumes/jellyfin-music

# The live databases and their -wal (relative to the data volume).
DB_FILES="data/jellyfin.db data/jellyfin.db-wal data/playback_reporting.db data/playback_reporting.db-wal data/introskipper/introskipper-v2.db data/introskipper/introskipper-v2.db-wal data/streamyfin_plugin.db data/streamyfin_plugin.db-wal"
# Carried as files: META_TREE is the 4 GiB metadata tree (immutable between provider
# fetches), STATE_TREE is small.
META_TREE="metadata"
STATE_TREE="config root plugins data/ScheduledTasks data/playlists data/attachments data/SQLiteBackups data/device.txt data/splashscreen.png data/neptune-tmdb-enrichment.json data/.jellyfin-data .jellyfin-data"
KNOWN_TOP=".jellyfin-data config data log metadata plugins root"
KNOWN_DATA=".jellyfin-data SQLiteBackups ScheduledTasks attachments device.txt introskipper jellyfin.db jellyfin.db-shm jellyfin.db-wal library.db-shm library.db-wal library.db.old library.db.old-shm library.db.old-wal neptune-tmdb-enrichment.json playback_reporting.db playback_reporting.db-wal playlists splashscreen.png streamyfin_plugin.db streamyfin_plugin.db-shm streamyfin_plugin.db-wal subtitles"
CACHE_TREE="audiodb-album audiodb-artist images imagesbyname omdb .jellyfin-cache"

usage() { die "usage: $0 dump <dir> | restore <dir> | sample <dir> | verify <dir>"; }
h16() { shasum -a 256 | cut -c1-16; }
# kv <key> <file>: the value of key=value, without echoing anything else.
kv() { awk -F= -v k="$1" '$1 == k { print substr($0, length(k) + 2) }' "$2"; }
now() { date +%s; }

# ---------------------------------------------------------------- source reads
# All of them run `sudo -n sh -c` / `sudo -n tar` and only read.

# src_dbstate <root> <path>...: size, mtime, SHA-256 of each file, "<path> missing", and
# a "journal <path>" line for any rollback journal beside the databases.
# shellcheck disable=SC2016  # expanded by the remote shell
src_dbstate() {
  src_framed sudo -n sh -c 'cd "$1" || exit; shift
    for f in "$@"; do
      case "$f" in *-wal) ;; *) [ -s "$f" ] || exit 1 ;; esac
      if [ -e "$f" ]; then
        size=$(stat -c %s "$f") && mtime=$(stat -c %.9Y "$f") && sum=$(sha256sum <"$f") || exit 1
        printf "%s %s %s %s\n" "$f" "$size" "$mtime" "${sum%% *}" || exit 1
      else
        case "$f" in *-wal) printf "%s missing\n" "$f" || exit 1 ;; *) exit 1 ;; esac
      fi
    done
    for f in data/*-journal data/introskipper/*-journal; do
      if [ -e "$f" ]; then printf "journal %s\n" "$f" || exit 1; fi
    done
    printf "%s\n" .complete' _ "$@"
}
# src_dbtar <before-state> <root> <path>...: tar of the files that existed in the state.
src_dbtar() {
  local before=$1 root=$2 present
  present=$(awk '$1 != "journal" && $2 != "missing" { print $1 }' <<<"$before")
  [ -n "$present" ] || die "internal error: no database file in the state (this is a script bug, not the source changing)"
  # shellcheck disable=SC2086  # a word list of paths without spaces
  src_run sudo -n tar -C "$root" -cf - $present
}
# src_treestate <root> <path>...: SHA-256 of the sorted (path, size, mtime) list, and the file count.
# shellcheck disable=SC2016
src_treestate() {
  local state
  state=$(src_framed sudo -n bash -o pipefail -c 'cd "$1" || exit; shift
    sum=$(find "$@" -type f -printf "%p %s %Ts\n" | LC_ALL=C sort | sha256sum) &&
      count=$(find "$@" -type f | wc -l) && printf "%s %s\n%s\n" "${sum%% *}" "$count" .complete' _ "$@") || return 1
  [[ $state =~ ^[0-9a-f]{64}\ [0-9]+$ ]] || return 1
  printf '%s\n' "$state"
}
src_treetar() {
  local root=$2
  shift 2
  src_run sudo -n tar -C "$root" -cf - "$@"
}

# stream_consistent <out.tar> <attempts> <statefn> <tarfn> <root> <path>...: stream until
# the state was identical before and after. Sets STATE (the before state) and ATTEMPTS.
# tar exits 1 when a file changed while it was read: that is a retry. Any other failure
# (tar 2, ssh 255, a script error) is reported as what it is and is never counted as the
# source changing.
stream_consistent() {
  local out=$1 max=$2 statefn=$3 tarfn=$4 root=$5 before after rc changed=0 errors=0 archive_state expected
  shift 5
  ATTEMPTS=0
  while [ "$ATTEMPTS" -lt "$max" ]; do
    ATTEMPTS=$((ATTEMPTS + 1))
    if ! before=$(SOURCE_STOPPED=1 "$statefn" "$root" "$@") || [ -z "$before" ]; then
      errors=$((errors + 1))
      log "attempt $ATTEMPTS: could not read the source state ($statefn failed); retrying"
      [ "$SOURCE_STOPPED" = 0 ] || break
      sleep 2
      continue
    fi
    if grep -q '^journal ' <<<"$before"; then
      changed=$((changed + 1))
      log "attempt $ATTEMPTS: a rollback journal exists beside a database (a write is in progress); retrying"
      [ "$SOURCE_STOPPED" = 0 ] || break
      sleep 2
      continue
    fi
    rc=0
    "$tarfn" "$before" "$root" "$@" >"$out.part" 2>/dev/null || rc=$?
    if [ "$rc" = 0 ]; then
      if ! tar_complete "$out.part" 2>/dev/null || ! after=$(SOURCE_STOPPED=1 "$statefn" "$root" "$@") || [ -z "$after" ]; then
        errors=$((errors + 1))
        log "attempt $ATTEMPTS: incomplete archive or failed final source state"
      elif [ "$before" != "$after" ]; then
        changed=$((changed + 1))
        log "attempt $ATTEMPTS: the source state differs after the stream (a file changed); retrying"
      else
        case $statefn in
          src_treestate)
            archive_state=$(tar_list "$out.part" "$out.list.part" "$@" 2>/dev/null) || archive_state=
            expected=${before%% *}
            [ "$(awk 'END { print NR+0 }' "$out.list.part" 2>/dev/null)" = "${before#* }" ] || archive_state= ;;
          src_dbstate)
            if tar_list "$out.part" "$out.list.part" >/dev/null 2>&1; then
              archive_state=$(<"$out.list.part")
            else archive_state=; fi
            expected=$(awk '$2 != "missing" { print $4 "  " $1 }' <<<"$before" | LC_ALL=C sort) ;;
          *) return 1 ;;
        esac
        if [ -n "$archive_state" ] && [ "$archive_state" = "$expected" ]; then
          if ! mv "$out.part" "$out"; then break; fi
          if [ "$statefn" != src_treestate ]; then rm -f "$out.list.part"; fi
          STATE=$before
          return 0
        fi
        errors=$((errors + 1))
        log "attempt $ATTEMPTS: archive differs from source state"
      fi
    elif [ "$rc" = 1 ]; then
      changed=$((changed + 1))
      log "attempt $ATTEMPTS: tar on the source reported a file changed while it was read; retrying"
    else
      errors=$((errors + 1))
      log "attempt $ATTEMPTS: the stream failed with status $rc (tar fatal error or ssh failure, NOT a source change); retrying"
    fi
    [ "$SOURCE_STOPPED" = 0 ] || break
    sleep 2
  done
  rm -f "$out.part" "$out.list.part"
  STREAM_FAIL="$changed attempt(s) saw the source change, $errors attempt(s) failed for another reason"
  return 1
}

# info_fields: read /System/Info/Public JSON on stdin; print version and hashes of Id and ServerName only.
info_fields() {
  local j
  j=$(cat)
  echo "version=$(jq -r '.Version' <<<"$j" 2>/dev/null || echo unreadable)"
  echo "id.sha=$(jq -j '.Id' <<<"$j" 2>/dev/null | h16)"
  echo "name.sha=$(jq -j '.ServerName' <<<"$j" 2>/dev/null | h16)"
  echo "wizard=$(jq -r '.StartupWizardCompleted' <<<"$j" 2>/dev/null || echo unreadable)"
}
src_info() { src_run docker exec "$SRC_CONTAINER" curl -fsS http://127.0.0.1:8096/System/Info/Public | info_fields; }

dump_info() {
  # shellcheck disable=SC2016  # expanded by the remote shell
  src_framed sh -c 'docker exec "$1" curl -fsS "$2" && printf "\n%s\n" .complete' _ "$SRC_CONTAINER" http://127.0.0.1:8096/System/Info/Public | info_fields
}

dump_inspect() {
  # shellcheck disable=SC2016  # expanded by the remote shell
  src_framed sh -c 'docker inspect "$1" --format "$2" && printf "%s\n" .complete' _ "$SRC_CONTAINER" "$1"
}

# Rebuild the public-info fields from the cold snapshot (DeviceId.cs and ApplicationHost.cs).
cold_info() {
  local image version fields hostname name_hash
  image=$(dump_inspect '{{.Config.Image}}') || die 'cannot inspect Jellyfin image'
  version=$(source_image_tag "$image")
  if [[ $version =~ ^[0-9]+\.[0-9]+$ ]]; then version=$version.0; fi
  [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'cold dump requires a numeric Jellyfin version tag'
  fields=$(python3 -I -c '
import hashlib, sys, uuid, xml.etree.ElementTree as ET
from pathlib import Path

root = Path(sys.argv[1])
device = (root / "data/device.txt").read_bytes().decode("utf-8-sig")
uuid.UUID(device.strip())
config = ET.parse(root / "config/system.xml")
wizard = config.findtext("IsStartupWizardCompleted")
if wizard not in ("true", "false"):
    raise ValueError("invalid startup wizard flag")

def digest(value):
    return hashlib.sha256(value.encode("utf-8")).hexdigest()[:16]

print("id.sha=" + digest(device))
print("wizard=" + wizard)
name = config.findtext("ServerName")
if name:
    print("name.sha=" + digest(name))
' "$1" 2>/dev/null) || die 'cannot read persisted Jellyfin identity in the cold dump'
  if ! grep -q '^name.sha=' <<<"$fields"; then
    hostname=$(dump_inspect '{{.Config.Hostname}}') || die 'cannot inspect Jellyfin hostname'
    [ -n "$hostname" ] || die 'empty Jellyfin hostname'
    name_hash=$(printf '%s' "$hostname" | h16)
    printf 'name.sha=%s\n' "$name_hash"
  fi
  printf 'version=%s\n%s\n' "$version" "$fields"
}

# tar_list <tar> <list-out> [required member...]: read a tar as a stream (nothing is extracted: the laptop's
# filesystem is case-insensitive and the source has directories that differ only in case,
# so an extraction merges them). Writes "sha256  path" for every regular file, sorted
# bytewise (like LC_ALL=C sort), to <list-out>, and prints the SHA-256 of the sorted
# "path size mtime" lines: the same value src_treestate computes on the source.
tar_list() {
  python3 -I -c '
import hashlib, sys, tarfile
tf = tarfile.open(sys.argv[1], mode="r|", encoding="utf-8", errors="surrogateescape")
shas, stats = [], []
required = set(sys.argv[3:])
for m in tf:
    required.discard(m.name)
    if not m.isreg():
        continue
    h = hashlib.sha256()
    f = tf.extractfile(m)
    while True:
        b = f.read(1 << 20)
        if not b:
            break
        h.update(b)
    p = m.name.encode("utf-8", "surrogateescape")
    shas.append(h.hexdigest().encode() + b"  " + p)
    stats.append(p + b" %d %d" % (m.size, int(m.mtime)))
if required:
    sys.exit(1)
shas.sort()
stats.sort()
with open(sys.argv[2], "wb") as out:
    out.write(b"".join(l + b"\n" for l in shas))
print(hashlib.sha256(b"".join(l + b"\n" for l in stats)).hexdigest())
' "$@"
}

# analyze_dbs <dir> <out>: file.<path>=sha256 of the files as extracted (before SQLite
# touches them), then, per database, integrity.<name>= and count.<name>.<table>=.
# The -shm is removed first: SQLite rebuilds the wal-index from the -wal.
DBS="jellyfin:data/jellyfin.db playback_reporting:data/playback_reporting.db introskipper:data/introskipper/introskipper-v2.db streamyfin:data/streamyfin_plugin.db"
db_tables() { sqlite3 -readonly "$1" "select name from sqlite_master where type='table' and name not like 'sqlite_%' order by 1"; }
analyze_dbs() {
  local d=$1 out=$2 f e n t
  : >"$out"
  for f in $DB_FILES; do
    if [ -f "$d/$f" ]; then echo "file.$f=$(shasum -a 256 <"$d/$f" | cut -c1-64)" >>"$out"; fi
  done
  find "$d" -name '*-shm' -delete
  for e in $DBS; do
    n=${e%%:*}
    f=$d/${e#*:}
    echo "integrity.$n=$(sqlite3 "$f" 'PRAGMA integrity_check;' 2>&1 | tr '\n' ' ' | sed 's/ $//')" >>"$out"
    for t in $(db_tables "$f"); do
      echo "count.$n.$t=$(sqlite3 "$f" "select count(*) from \"$t\"")" >>"$out"
    done
  done
}

# ------------------------------------------------------------------------ dump

DUMP_DIR=
DUMP_TMP=
dump_cleanup() {
  [ -z "$DUMP_DIR" ] || rm -f "$DUMP_DIR"/*.part
  [ -z "$DUMP_TMP" ] || rm -rf "$DUMP_TMP"
}


cmd_dump() {
  local dir=${1:-} d t0 f sha n a_me a_st a_ca a_db names details before_db after_meta after_cache s_me s_ca e
  [ -n "$dir" ] || usage
  need ssh sqlite3 shasum tar jq awk find xargs python3
  # Dump files hold personal data: mode 600 from creation, not chmod-ed at the end.
  umask 077
  mkdir -p "$dir"
  chmod 700 "$dir"
  rm -f "$dir"/*.tar "$dir"/*.part "$dir"/*.txt
  DUMP_DIR=$dir
  trap dump_cleanup EXIT
  t0=$(now)
  : >"$dir/summary.txt.part"

  log "the source container and the names on its data volume"
  if [ "$SOURCE_STOPPED" = 0 ]; then
    details=$(dump_inspect '{{.Name}} {{.State.StartedAt}} {{.State.Health.Status}}') || die 'cannot inspect Jellyfin container'
    [ -n "$details" ] || die 'empty Jellyfin container inspection'
    echo "container=$details"
  fi
  # shellcheck disable=SC2016  # expanded by the remote shell
  names=$(src_framed sudo -n bash -o pipefail -c 'cd "$1" && ls -A . | tr "\n" " " &&
    printf "\n" && ls -A data | tr "\n" " " && printf "\n%s\n" .complete' _ "$SRC_DATA") || die 'cannot read Jellyfin volume listing'
  [[ $names == ?*$'\n'?* && $names != *$'\n'*$'\n'* ]] || die 'incomplete Jellyfin volume listing'
  for n in $(head -1 <<<"$names"); do
    case " $KNOWN_TOP " in *" $n "*) ;; *) die "new top-level entry on the data volume: $n; decide whether it is state" ;; esac
  done
  for n in $(tail -1 <<<"$names"); do
    case " $KNOWN_DATA " in *" $n "*) ;; *) die "new entry in data/: $n; decide whether it is state" ;; esac
  done
  if [ "$SOURCE_STOPPED" = 1 ]; then
    echo 'No live process: open database files not inspected.' >"$dir/open-files.txt"
  else
    log 'counting open database descriptors (Jellyfin opens the database per operation, so zero is valid)'
    # shellcheck disable=SC2016
    src_framed bash -o pipefail -c 'p=$(docker inspect "$1" --format "{{.State.Pid}}") && [[ $p =~ ^[1-9][0-9]*$ ]] || exit 1
      sudo -n ls -l "/proc/$p/fd" | awk '\''$NF ~ /^\/config\/.*\.db/ { n++ } END { print n+0 }'\'' &&
        printf "%s\n" .complete' _ "$SRC_CONTAINER" >"$dir/open-files.txt.part" || die 'cannot count open Jellyfin database descriptors'
    [[ $(<"$dir/open-files.txt.part") =~ ^[0-9]+$ ]] || die 'invalid open Jellyfin descriptor count'
    mv "$dir/open-files.txt.part" "$dir/open-files.txt"
    dump_info >>"$dir/summary.txt.part" || die 'cannot read Jellyfin public info'
    if ! grep -Eq '^version=[0-9]+\.[0-9]+\.[0-9]+' "$dir/summary.txt.part" ||
      ! grep -Eq '^wizard=(true|false)$' "$dir/summary.txt.part"; then die 'invalid Jellyfin public info'; fi
  fi

  # Order, and why it is acceptable: the big, slow-moving tree first, the cache next, the
  # small state tree after it, and the databases LAST, so the rows are never older than the
  # files they point at by more than the few seconds the database stream takes. Every stage
  # is accepted only on an unchanged before/after state. At the end the state of the first
  # two trees is read once more: if the metadata or cache tree changed during the whole
  # dump, the dump is refused and must be repeated.
  # shellcheck disable=SC2086
  stream_consistent "$dir/meta.tar" 3 src_treestate src_treetar "$SRC_DATA" $META_TREE || die "the metadata tree could not be copied consistently: $STREAM_FAIL"
  a_me=$ATTEMPTS
  s_me=$STATE
  # shellcheck disable=SC2086
  stream_consistent "$dir/cache.tar" 3 src_treestate src_treetar "$SRC_CACHE" $CACHE_TREE || die "the cache tree could not be copied consistently: $STREAM_FAIL"
  a_ca=$ATTEMPTS
  s_ca=$STATE
  # shellcheck disable=SC2086
  stream_consistent "$dir/state.tar" 8 src_treestate src_treetar "$SRC_DATA" $STATE_TREE || die "the state tree could not be copied consistently: $STREAM_FAIL"
  a_st=$ATTEMPTS
  {
    echo "tree.metadata.source=$s_me"
    echo "tree.cache.source=$s_ca"
    echo "tree.state.source=$STATE"
  } >>"$dir/summary.txt.part"
  # shellcheck disable=SC2086
  stream_consistent "$dir/db.tar" 12 src_dbstate src_dbtar "$SRC_DATA" $DB_FILES || die "the databases could not be copied consistently: $STREAM_FAIL"
  a_db=$ATTEMPTS
  before_db=$STATE
  # shellcheck disable=SC2086
  after_meta=$(src_treestate "$SRC_DATA" $META_TREE) || die 'cannot reread Jellyfin metadata state'
  # shellcheck disable=SC2086
  after_cache=$(src_treestate "$SRC_CACHE" $CACHE_TREE) || die 'cannot reread Jellyfin cache state'
  [ "$after_meta" = "$s_me" ] || die "the metadata tree changed while the rest was copied; run dump again"
  [ "$after_cache" = "$s_ca" ] || die "the cache tree changed while the rest was copied; run dump again"

  d=$(mktemp -d)
  DUMP_TMP=$d
  chmod 700 "$d"
  mkdir "$d/db" "$d/state"
  tar -C "$d/db" -xf "$dir/db.tar"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    for e in $DBS; do
      [ -f "$d/db/${e#*:}" ] || die "cold dump is missing the ${e%%:*} database"
    done
  fi
  analyze_dbs "$d/db" "$dir/dbsummary.txt"
  while read -r f _ _ sha; do
    case $f in journal | *missing*) continue ;; esac
    [ "$sha" = missing ] && continue
    [ "$(kv "file.$f" "$dir/dbsummary.txt")" = "$sha" ] || die "the file $f in the stream differs from the checksum the source reported"
  done <<<"$before_db"
  printf '%s\n' "$before_db" | awk '{ if ($2 == "missing") print $1 " missing"; else if ($1 == "journal") print "journal-present " $2; else print $1 " size=" $2 " mtime=" $3 " sha256=" $4 }' >"$dir/source-files.txt"
  cat "$dir/dbsummary.txt" >>"$dir/summary.txt.part"

  log "recording the tree member lists verified during the streams"
  tar -C "$d/state" -xf "$dir/state.tar"
  if [ "$SOURCE_STOPPED" = 1 ]; then cold_info "$d/state" >>"$dir/summary.txt.part"; fi
  for n in state:tree.state.source meta:tree.metadata.source cache:tree.cache.source; do
    case ${n%%:*} in meta) f=$dir/list-metadata.txt ;; *) f=$dir/list-${n%%:*}.txt ;; esac
    mv "$dir/${n%%:*}.tar.list.part" "$f"
  done
  {
    echo "tree.state.files=$(wc -l <"$dir/list-state.txt" | tr -d ' ')"
    echo "tree.state.sha=$(h16 <"$dir/list-state.txt")"
    echo "tree.metadata.files=$(wc -l <"$dir/list-metadata.txt" | tr -d ' ')"
    echo "tree.metadata.sha=$(h16 <"$dir/list-metadata.txt")"
    echo "tree.cache.files=$(wc -l <"$dir/list-cache.txt" | tr -d ' ')"
    echo "tree.cache.sha=$(h16 <"$dir/list-cache.txt")"
    echo "tar.state.sha=$(h16 <"$dir/state.tar")"
    echo "tar.meta.sha=$(h16 <"$dir/meta.tar")"
    echo "tar.cache.sha=$(h16 <"$dir/cache.tar")"
    echo "tar.db.sha=$(h16 <"$dir/db.tar")"
    echo "attempts.metadata=$a_me attempts.cache=$a_ca attempts.state=$a_st attempts.databases=$a_db"
    # Library definitions: option names only (no names or paths of media).
    echo "libraries=$(find "$d/state/root/default" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
    echo "libraries.write-into-media-folders=$(grep -l -E '<(SaveLocalMetadata|SaveSubtitlesWithMedia|SaveLyricsWithMedia|SaveTrickplayWithMedia)>true<' "$d"/state/root/default/*/options.xml 2>/dev/null | wc -l | tr -d ' ')"
    for n in SaveLocalMetadata SaveSubtitlesWithMedia SaveLyricsWithMedia SaveTrickplayWithMedia EnableRealtimeMonitor EnableInternetProviders EnableAutomaticSeriesGrouping; do
      echo "libraries.$n.true=$(grep -l "<$n>true<" "$d"/state/root/default/*/options.xml 2>/dev/null | wc -l | tr -d ' ')"
    done
    echo "dump.seconds=$(($(now) - t0))"
  } >>"$dir/summary.txt.part"
  if grep '^integrity\.' "$dir/summary.txt.part" | grep -qv '=ok$'; then die "integrity_check on a copy did not say ok"; fi
  mv "$dir/summary.txt.part" "$dir/summary.txt"
  date -u +%Y-%m-%dT%H:%M:%SZ >"$dir/dumped-at.txt"
  log "dump finished in $(($(now) - t0)) s. Attempts needed: metadata $a_me, cache $a_ca, state $a_st, databases $a_db. Recorded:"
  cat "$dir/source-files.txt"
  grep -v '^file\.' "$dir/summary.txt" | grep -v '^name.sha\|^id.sha'
}

# --------------------------------------------------------------------- restore

# put_tar <tar> <dest> <want> <path>...: unpack a tar into the helper pod through
# `kubectl exec -i ... tar -xf -`, then compare ONE hash over (content hash, path) of every
# file under the listed paths on the volume with <want>, the same hash taken from the
# dump's own list. Content, not names: a cut-off last file cannot pass. Why tar: a plain
# `cat >file` over `kubectl exec -i` truncated files in other images; tar streams arrive
# complete. Retried up to 3 times.
put_tar() {
  local src=$1 dest=$2 want=$3 n got
  shift 3
  for n in 1 2 3; do
    kubectl exec -i -n "$NS" "$HELPER" -- tar -C "$dest" --no-same-owner -xf - <"$src" 2>/dev/null || true
    # shellcheck disable=SC2016  # expanded by the container's shell
    got=$(kubectl exec -n "$NS" "$HELPER" -- sh -c 'cd "$1" && shift && find "$@" -type f -print0 | xargs -0 -n 64 sha256sum | LC_ALL=C sort | sha256sum | cut -c1-16' _ "$dest" "$@")
    [ "$got" = "$want" ] && return 0
    log "unpacking $(basename "$src") into $dest failed the content check (attempt $n); emptying those paths and retrying"
    # shellcheck disable=SC2016  # expanded by the container's shell
    kubectl exec -n "$NS" "$HELPER" -- sh -c 'cd "$1" && shift && rm -rf "$@"' _ "$dest" "$@" || true
  done
  die "could not unpack $(basename "$src") into the helper pod"
}

RESTORE_REPLICAS=1
APP_STOPPED=0
restore_state() {
  log "removing the helper pod, resuming Flux and scaling $DEP to $RESTORE_REPLICAS"
  kubectl delete pod "$HELPER" -n "$NS" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  flux_resume "$KS"
  kubectl scale "deploy/$DEP" -n "$NS" --replicas="$RESTORE_REPLICAS" >/dev/null
  kubectl rollout status "deploy/$DEP" -n "$NS" --timeout=600s >&2
}

# stop_app: suspend Flux (through flux_suspend: a plain patch does not hold) and scale to 0.
stop_app() {
  RESTORE_REPLICAS=$(kubectl get "deploy/$DEP" -n "$NS" -o jsonpath='{.spec.replicas}')
  [ "${RESTORE_REPLICAS:-0}" -ge 1 ] || RESTORE_REPLICAS=1
  APP_STOPPED=1
  flux_suspend "$KS"
  kubectl scale "deploy/$DEP" -n "$NS" --replicas=0 >/dev/null
  kubectl wait --for=delete pod -l app.kubernetes.io/name=jellyfin -n "$NS" --timeout=180s >/dev/null
}

# start_helper: a pod with the app's image and user on the config and cache volumes only.
start_helper() {
  local image
  image=$(kubectl get "deploy/$DEP" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')
  kubectl delete pod "$HELPER" -n "$NS" --ignore-not-found --wait=true >/dev/null
  kubectl apply -n "$NS" -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $HELPER
  labels:
    app.kubernetes.io/name: $HELPER
spec:
  automountServiceAccountToken: false
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 1000
    fsGroup: 1000
    fsGroupChangePolicy: OnRootMismatch
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: tar
      image: $image
      command: [sleep, "7200"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: [ALL]
      resources:
        requests:
          cpu: 10m
          memory: 32Mi
        limits:
          memory: 256Mi
      volumeMounts:
        - {name: config, mountPath: /config}
        - {name: cache, mountPath: /cache}
  volumes:
    - name: config
      persistentVolumeClaim:
        claimName: config
    - name: cache
      persistentVolumeClaim:
        claimName: cache
EOF
  kubectl wait --for=condition=Ready "pod/$HELPER" -n "$NS" --timeout=240s >/dev/null
}

# Scheduled task history in the dump names the trigger files restore holds.
task_ids() { sed -nE 's#^.{64}  data/ScheduledTasks/([0-9a-f-]+)\.js$#\1#p' "$1/list-state.txt"; }

# hold_tasks <dir>: write "[]" as the trigger list of every task known from the dump.
hold_tasks() {
  local dir=$1 ids n
  ids=$(task_ids "$dir")
  [ -n "$ids" ] || die "no scheduled task history in the dump; cannot hold the tasks"
  # shellcheck disable=SC2016  # expanded by the container's shell
  kubectl exec -i -n "$NS" "$HELPER" -- sh -c 'mkdir -p /config/config/ScheduledTasks && cd /config/config/ScheduledTasks && while read -r id; do printf "[]" >"$id.js"; done' <<<"$ids"
  # shellcheck disable=SC2016
  n=$(kubectl exec -n "$NS" "$HELPER" -- sh -c 'cd /config/config/ScheduledTasks && for f in *.js; do [ "$(cat "$f")" = "[]" ] && echo "$f"; done | wc -l')
  [ "$n" = "$(wc -l <<<"$ids" | tr -d ' ')" ] || die "task hold: $n files written, expected $(wc -l <<<"$ids" | tr -d ' ')"
  echo "task hold: $n files config/ScheduledTasks/<id>.js contain [] (deviation, see the header; undone with HOLD_TASKS=0)"
}

cmd_restore() {
  local dir=${1:-} f want got t0 t1 bad
  [ -f "$dir/db.tar" ] && [ -f "$dir/state.tar" ] && [ -f "$dir/meta.tar" ] && [ -f "$dir/cache.tar" ] || die "no complete dump in $dir (run dump first)"
  [ -f "$dir/dbsummary.txt" ] || die "no $dir/dbsummary.txt (run dump first)"
  need kubectl tar shasum
  refuse_cutover_egress "$NS" restore
  t0=$(now)
  trap restore_state EXIT
  log "suspending Flux Kustomization $KS and stopping $DEP"
  stop_app
  log "starting a helper pod on the config and cache volumes (same image and user as the app)"
  start_helper
  log "emptying both volumes, then unpacking the dump (replaces any earlier restore; running it twice gives the same result)"
  kubectl exec -n "$NS" "$HELPER" -- find /config /cache -mindepth 1 -delete
  t1=$(now)
  # shellcheck disable=SC2086
  put_tar "$dir/state.tar" /config "$(h16 <"$dir/list-state.txt")" $STATE_TREE
  log "state tree unpacked ($(($(now) - t1)) s)"
  t1=$(now)
  # shellcheck disable=SC2086
  put_tar "$dir/meta.tar" /config "$(h16 <"$dir/list-metadata.txt")" $META_TREE
  log "metadata tree unpacked ($(($(now) - t1)) s)"
  # shellcheck disable=SC2086
  put_tar "$dir/cache.tar" /cache "$(h16 <"$dir/list-cache.txt")" $CACHE_TREE
  kubectl exec -i -n "$NS" "$HELPER" -- tar -C /config --no-same-owner -xf - <"$dir/db.tar"
  if [ "$HOLD_TASKS" = 1 ]; then hold_tasks "$dir"; else echo "task hold: off (HOLD_TASKS=0); dumped trigger files unchanged"; fi
  bad=0
  for f in $DB_FILES; do
    want=$(kv "file.$f" "$dir/dbsummary.txt")
    [ -n "$want" ] || continue
    got=$(kubectl exec -n "$NS" "$HELPER" -- sha256sum "/config/$f" | cut -c1-64)
    if [ "$want" = "$got" ]; then echo "PASS volume-db $f sha256 equals the dump"; else echo "FAIL volume-db $f"; bad=$((bad + 1)); fi
  done
  [ "$bad" = 0 ] || die "$bad database file(s) on the volume differ from the dump"
  got=$(kubectl exec -n "$NS" "$HELPER" -- sh -c 'find /config /cache -mindepth 1 ! -user 1000 | wc -l')
  echo "files on the volumes not owned by uid 1000: $got"
  [ "$got" = 0 ] || die "files not owned by the app's user"
  # shellcheck disable=SC2016
  kubectl exec -n "$NS" "$HELPER" -- sh -c 'echo "config files: $(find /config -type f | wc -l), cache files: $(find /cache -type f | wc -l)"; du -sk /config /cache | tr "\t" " "'
  log "restore finished in $(($(now) - t0)) s; $DEP starts when the trap scales it back up"
}

# ---------------------------------------------------------------------- sample

# DEV ONLY. The dev cluster cannot reach the NFS exports, so copy a few of the smallest
# entries into the dev hostPath volumes at the same relative paths. Each static volume IS
# the directory the pod mounts: jellyfin-media is the source's media/ directory (movies/,
# tv/, youtube/shows/ directly under its root) and jellyfin-music is the music export.
# (No subPath: a hostPath with subPath does not work on the dev cluster, where the kubelet
# runs in its own mount namespace.)
# Plan: <volume>:<source root>:<directory under the root>:<how many>:<minimum bytes>.
# One movie, two TV entries (the smallest ones, which may be tiny), one YouTube show
# with at least 20 MiB of real content, one music entry.
SAMPLE_PLAN="media:$SRC_MEDIA/media:movies:1:1 media:$SRC_MEDIA/media:tv:2:1 media:$SRC_MEDIA/media:youtube/shows:1:20971520 music:$SRC_MUSIC:.:1:1"

SAMPLE_CLEAN=0
sample_cleanup() {
  [ "$SAMPLE_CLEAN" = 1 ] || return 0
  timeout 180 kubectl delete namespace "$SAMPLE_NS" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  log "resuming Flux and scaling $DEP to $RESTORE_REPLICAS"
  flux_resume "$KS"
  kubectl scale "deploy/$DEP" -n "$NS" --replicas="$RESTORE_REPLICAS" >/dev/null
  kubectl rollout status "deploy/$DEP" -n "$NS" --timeout=600s >&2
}

# sample_pick <root> <dir> <count> <min-bytes>: "<bytes><TAB><path relative to root>" of the
# smallest entries of at least <min-bytes>. Hidden and @-prefixed entries are skipped.
# shellcheck disable=SC2016
sample_pick() {
  local root=$1 dir=$2 count=$3 min=$4
  src_run sudo -n sh -c 'cd "$1/$2" && find . -mindepth 1 -maxdepth 1 ! -name ".*" ! -name "@*" -exec du -sb {} +' _ "$root" "$dir" |
    sort -n | awk -F'\t' -v min="$min" -v n="$count" -v d="$dir" '$1 >= min && n > 0 { n--; sub(/^\.\//, "", $2); print $1 "\t" (d == "." ? "" : d "/") $2 }'
}

cmd_sample() {
  local dir=${1:-} total=0 size rel spec vol root sub count min image n=0
  need kubectl ssh
  [ -d "$dir" ] || die "no $dir (run dump first)"
  kubectl get secret dev-ca -n cert-manager >/dev/null 2>&1 || die "refusing to run: this is not the dev cluster (no dev-ca secret)"
  umask 077
  : >"$dir/sample.txt"
  for spec in $SAMPLE_PLAN; do
    IFS=: read -r vol root sub count min <<<"$spec"
    while IFS=$'\t' read -r size rel; do
      total=$((total + size))
      n=$((n + 1))
      printf '%s\t%s\t%s\t%s\n' "$vol" "$root" "$size" "$rel" >>"$dir/sample.txt"
    done < <(sample_pick "$root" "$sub" "$count" "$min")
  done
  [ "$n" -gt 0 ] || die "nothing selected"
  [ "$total" -le $((SAMPLE_MAX_MIB * 1048576)) ] || die "the sample is $((total / 1048576)) MiB, over the budget of $SAMPLE_MAX_MIB MiB (SAMPLE_MAX_MIB)"
  log "sample: $n entries, $((total / 1048576)) MiB (budget $SAMPLE_MAX_MIB MiB); the entry names are only in $dir/sample.txt"
  image=$(kubectl get "deploy/$DEP" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')
  SAMPLE_CLEAN=1
  trap sample_cleanup EXIT
  log "suspending Flux Kustomization $KS and stopping $DEP while the files are copied (a running watcher or scan would see half-written files)"
  stop_app
  kubectl delete namespace "$SAMPLE_NS" --ignore-not-found --wait=true >/dev/null
  # A short-lived privileged namespace: the dev volumes are root-owned hostPaths, which a
  # Pod Security `restricted` pod may not write to.
  kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $SAMPLE_NS
  labels:
    pod-security.kubernetes.io/enforce: privileged
---
apiVersion: v1
kind: Pod
metadata:
  name: sample
  namespace: $SAMPLE_NS
spec:
  automountServiceAccountToken: false
  restartPolicy: Never
  containers:
    - name: tar
      image: $image
      command: [sleep, "3600"]
      volumeMounts:
        - {name: media, mountPath: /dest/media}
        - {name: music, mountPath: /dest/music}
  volumes:
    - name: media
      hostPath:
        path: $DEV_MEDIA_HOSTPATH
        type: DirectoryOrCreate
    - name: music
      hostPath:
        path: $DEV_MUSIC_HOSTPATH
        type: DirectoryOrCreate
EOF
  kubectl wait --for=condition=Ready pod/sample -n "$SAMPLE_NS" --timeout=240s >/dev/null
  kubectl exec -n "$SAMPLE_NS" sample -- find /dest/media /dest/music -mindepth 1 -delete
  for vol in media music; do
    local -a rels=()
    root=
    # read assigns empty strings to its variables at EOF, so root is set inside the loop only.
    while IFS=$'\t' read -r _ r _ rel; do
      root=$r
      rels+=("$rel")
    done < <(awk -F'\t' -v v="$vol" '$1 == v' "$dir/sample.txt")
    [ "${#rels[@]}" -gt 0 ] || continue
    log "copying ${#rels[@]} $vol entries (read-only sudo tar on the source, streamed)"
    src_run sudo -n tar -C "$root" -cf - -- "${rels[@]}" | kubectl exec -i -n "$SAMPLE_NS" sample -- tar -C "/dest/$vol" --no-same-owner -xf -
    unset rels
  done
  # shellcheck disable=SC2016
  kubectl exec -n "$SAMPLE_NS" sample -- sh -c 'for v in media music; do echo "$v: files $(find /dest/$v -type f | wc -l), bytes $(find /dest/$v -type f -exec stat -c %s {} + | awk "{s+=\$1} END {print s+0}")"; done; ls /dest/media 2>/dev/null | tr "\n" " "; echo'
  # Record content hashes of what landed, for verify (path relative to each volume).
  # shellcheck disable=SC2016
  kubectl exec -n "$SAMPLE_NS" sample -- sh -c 'cd /dest && find media music -type f -exec sha256sum {} + | LC_ALL=C sort' >"$dir/sample-hashes.txt"
  log "sample copied; $(wc -l <"$dir/sample-hashes.txt" | tr -d ' ') files hashed in $dir/sample-hashes.txt"
}

# ---------------------------------------------------------------------- verify

# Tables whose rows the copy may change by itself, as "<db>.<table>". Their counts and
# hashes are reported as INFO with the reason, never as a pass. Empty unless measured.
SELF_CHANGING=${SELF_CHANGING:-}
# Files the app rewrites by itself (task results). Changes there are reported as INFO with
# the names of the changed keys, never the values; a change anywhere else fails.
SELF_REWRITTEN_GLOB="data/ScheduledTasks/*"

INJECTED=0
VERIFY_T0=0
VERIFY_REPORTED=0

verify_exit() {
  local rc=$?
  if [ "$VERIFY_REPORTED" = 0 ]; then echo 'RESULT: verify aborted'; fi
  verify_cleanup
  return "$rc"
}

verify_cleanup() {
  trap - EXIT
  set +e
  if [ "$INJECTED" = 1 ]; then
    log "removing the temporary credential: putting back the database files that were on the volume before it was created"
    kubectl scale "deploy/$DEP" -n "$NS" --replicas=0 >/dev/null
    timeout 180 kubectl wait --for=delete pod -l app.kubernetes.io/name=jellyfin -n "$NS" --timeout=170s >/dev/null
    start_helper
    kubectl exec -n "$NS" "$HELPER" -- rm -f /config/data/jellyfin.db-shm /config/data/jellyfin.db-wal
    kubectl exec -i -n "$NS" "$HELPER" -- tar -C /config --no-same-owner -xf - <"$WORK/orig.tar"
    local want got
    want=$(cat "$WORK/orig.sha")
    got=$(kubectl exec -n "$NS" "$HELPER" -- sha256sum /config/data/jellyfin.db | cut -c1-64)
    if [ "$want" = "$got" ]; then log "database on the volume is byte-identical to the one before verify (sha256 prefix ${got:0:12})"; else log "ERROR: the database on the volume differs from the pre-verify file; run restore"; fi
    INJECTED=0
  fi
  [ -z "$WORK" ] || rm -rf "$WORK"
  if [ "$APP_STOPPED" = 1 ]; then restore_state; fi
}

# pod_dbstate <files...>: name, size, mtime of files under /config in the running pod.
pod_dbstate() { kubectl exec -n "$NS" "deploy/$DEP" -- sh -c 'cd /config && stat -c "%n %s %Y" "$@"' _ "$@"; }
# pod_dbs <outdir>: a copy of the databases the running pod has, accepted only when name,
# size and mtime were identical before and after the stream (retry loop).
pod_dbs() {
  local out=$1 a b n files
  for n in 1 2 3 4 5; do
    # shellcheck disable=SC2016,SC2086  # expanded by the container's shell; DB_FILES is a word list
    files=$(kubectl exec -n "$NS" "deploy/$DEP" -- sh -c 'cd /config && for f in "$@"; do [ -e "$f" ] && echo "$f"; done; true' _ $DB_FILES | tr '\n' ' ')
    # shellcheck disable=SC2086
    a=$(pod_dbstate $files)
    rm -rf "$out"
    mkdir -p "$out"
    # shellcheck disable=SC2086
    kubectl exec -n "$NS" "deploy/$DEP" -- tar -C /config -cf - $files | tar -C "$out" -xf -
    # shellcheck disable=SC2086
    b=$(pod_dbstate $files)
    if [ "$a" = "$b" ]; then
      POD_DB_ATTEMPTS=$n
      return 0
    fi
    sleep 2
  done
  die "the copy's databases kept changing"
}

# db_summary <dir> <out>: per database integrity, and per table the row count and a hash of
# the sorted rows. Row contents are hashed, never printed. The expected side is computed in
# the same run by the same sqlite3 (two builds render REAL values differently).
db_summary() {
  local d=$1 out=$2 e n f t
  : >"$out"
  find "$d" -name '*-shm' -delete
  for e in $DBS; do
    n=${e%%:*}
    f=$d/${e#*:}
    echo "integrity.$n=$(sqlite3 "$f" 'PRAGMA integrity_check;' 2>&1 | tr '\n' ' ' | sed 's/ $//')" >>"$out"
    for t in $(db_tables "$f"); do
      echo "rows.$n.$t=$(sqlite3 -readonly "$f" "select count(*) from \"$t\""),$(sqlite3 -readonly "$f" "select * from \"$t\"" | LC_ALL=C sort | h16)" >>"$out"
    done
  done
}

# pod_hashes <paths...>: "sha256  path" of every file under /config/<paths>, sorted bytewise.
pod_hashes() {
  # shellcheck disable=SC2016
  kubectl exec -n "$NS" "deploy/$DEP" -- sh -c 'cd /config && find "$@" -type f -print0 2>/dev/null | xargs -0 -r -n 64 sha256sum | LC_ALL=C sort' _ "$@" || true
}
# list_diff <expected> <actual>: "changed|missing|extra <path>" lines.
list_diff() {
  awk 'FILENAME == ARGV[1] { a[substr($0, 67)] = substr($0, 1, 64); next }
       { p = substr($0, 67); b[p] = substr($0, 1, 64) }
       END { for (p in a) { if (!(p in b)) print "missing", p; else if (a[p] != b[p]) print "changed", p }
             for (p in b) if (!(p in a)) print "extra", p }' "$1" "$2" | LC_ALL=C sort
}
# changed_keys <expected-file> <actual-file>: names (never values) of the XML elements or JSON
# keys that differ.
changed_keys() {
  python3 -I -c '
import json, sys, xml.etree.ElementTree as ET
def flat(p):
    d = {}
    raw = open(p, "rb").read()
    if p.endswith(".xml") or raw.lstrip()[:1] == b"<":
        def walk(e, pre):
            tag = pre + "/" + e.tag.split("}")[-1]
            kids = list(e)
            if not kids:
                d.setdefault(tag, []).append((e.text or "").strip())
            for a, v in e.attrib.items():
                d.setdefault(tag + "@" + a, []).append(v)
            for k in kids:
                walk(k, tag)
        walk(ET.fromstring(raw), "")
    else:
        def walk(o, pre):
            if isinstance(o, dict):
                for k, v in o.items():
                    walk(v, pre + "/" + k)
            elif isinstance(o, list):
                for v in o:
                    walk(v, pre + "[]")
            else:
                d.setdefault(pre, []).append(repr(o))
        walk(json.loads(raw.decode("utf-8-sig")), "")
    return d
try:
    a, b = flat(sys.argv[1]), flat(sys.argv[2])
    names = sorted(k for k in set(a) | set(b) if sorted(a.get(k, [])) != sorted(b.get(k, [])))
    print((", ".join(names[:12]) + (" ..." if len(names) > 12 else "")) if names else "(no element differs: whitespace or order only)")
except Exception:
    print("(unparseable)")
' "$1" "$2"
}

# copy_info: /System/Info/Public of the copy through the Gateway, retried for up to three
# minutes (the Gateway answers 503 until the pod is ready after a restart).
copy_info() {
  local n out code
  for n in $(seq 1 36); do
    out=$(gw_curl -w '\n%{http_code}' "https://$FQDN/System/Info/Public" 2>/dev/null || true)
    code=${out##*$'\n'}
    if [ "$code" = 200 ] && jq -e '.Version' >/dev/null 2>&1 <<<"${out%$'\n'*}"; then
      info_fields <<<"${out%$'\n'*}"
      return 0
    fi
    log "attempt $n: /System/Info/Public through the Gateway is not ready (HTTP ${code:-none})"
    sleep 5
  done
  die "the copy never answered /System/Info/Public through the Gateway"
}

# gw_wait: wait until /health through the Gateway answers (503 until the pod is ready).
gw_wait() {
  local n
  for n in $(seq 1 60); do
    [ "$(gw_curl "https://$FQDN/health" 2>/dev/null || true)" = Healthy ] && return 0
    sleep 5
  done
  die "the Gateway never answered /health with Healthy"
}

# fetch_sum <curl args...>: GET through the Gateway; prints "<status> <bytes> <sha256 prefix>".
# The body is hashed as it streams (nothing is stored).
fetch_sum() {
  gw_curl -w '\n__HTTP__%{http_code}' "$@" 2>/dev/null | python3 -I -c '
import hashlib, sys
h = hashlib.sha256(); n = 0; tail = b""
while True:
    c = sys.stdin.buffer.read(1 << 20)
    if not c:
        break
    tail += c
    if len(tail) > 12:
        k = len(tail) - 12
        h.update(tail[:k]); n += k; tail = tail[k:]
code = tail[-3:].decode("ascii", "replace") if tail.startswith(b"\n__HTTP__") else "none"
print(code, n, h.hexdigest()[:16])
' || echo "none 0 none"
}

# inject_key: create a credential on the COPY ONLY. The app is stopped, the database files
# are copied out, a row is added to ApiKeys on the laptop copy (the token is generated here and
# written only to $WORK/hdr, mode 600, through a pipe, never on a command line), and the files are
# put back. The original files are kept in $WORK/orig.tar; verify_cleanup puts them back, so the
# copy returns to the state it had before verify. Side effects while it exists: one extra ApiKeys
# row, two extra restarts of the app.
inject_key() {
  local tok n0 n1 ic
  log "creating a temporary credential on the copy (the app is stopped for a moment; Flux stays suspended until verify ends)"
  stop_app
  start_helper
  mkdir -p "$WORK/o" "$WORK/i/data"
  # shellcheck disable=SC2016
  kubectl exec -n "$NS" "$HELPER" -- sh -c 'cd /config && rm -f data/jellyfin.db-shm && tar -cf - data/jellyfin.db $(ls data/jellyfin.db-wal 2>/dev/null)' >"$WORK/orig.tar"
  tar -C "$WORK/o" -xf "$WORK/orig.tar"
  shasum -a 256 <"$WORK/o/data/jellyfin.db" | cut -c1-64 >"$WORK/orig.sha"
  # A clean stop leaves no -wal (or an empty one). A non-empty one would hold rows, so refuse.
  if [ -s "$WORK/o/data/jellyfin.db-wal" ]; then die "jellyfin.db-wal is not empty after the app stopped; refusing to modify the copy"; fi
  cp "$WORK/o/data/jellyfin.db" "$WORK/i/data/jellyfin.db"
  tok=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
  # No -readonly on this working copy: Apple's sqlite3 cannot open a WAL-mode database
  # read-only when no -wal file is beside it (error 14); the nixpkgs build can.
  n0=$(sqlite3 "$WORK/i/data/jellyfin.db" 'select count(*) from ApiKeys')
  # shellcheck disable=SC2059  # the SQL is the format string; the token is the only argument
  (umask 077; printf "insert into ApiKeys (DateCreated, DateLastActivity, Name, AccessToken) select DateCreated, DateLastActivity, 'verify-temporary', '%s' from ApiKeys limit 1;\nPRAGMA wal_checkpoint(TRUNCATE);\n" "$tok" | sqlite3 "$WORK/i/data/jellyfin.db" >/dev/null)
  n1=$(sqlite3 "$WORK/i/data/jellyfin.db" 'select count(*) from ApiKeys')
  ic=$(sqlite3 "$WORK/i/data/jellyfin.db" 'PRAGMA integrity_check')
  rm -f "$WORK/i/data/jellyfin.db-shm" "$WORK/i/data/jellyfin.db-wal"
  (umask 077; printf 'Authorization: MediaBrowser Token="%s"\n' "$tok" >"$WORK/hdr")
  tok=
  check cred.apikeys-rows-on-copy-only "$((n0 + 1))" "$n1"
  check cred.laptop-copy-integrity "ok" "$ic"
  INJECTED=1
  kubectl exec -n "$NS" "$HELPER" -- rm -f /config/data/jellyfin.db-shm /config/data/jellyfin.db-wal
  COPYFILE_DISABLE=1 tar -C "$WORK/i" -cf - data/jellyfin.db | kubectl exec -i -n "$NS" "$HELPER" -- tar -C /config --no-same-owner -xf -
  check cred.volume-db-is-the-modified-copy "$(shasum -a 256 <"$WORK/i/data/jellyfin.db" | cut -c1-64)" "$(kubectl exec -n "$NS" "$HELPER" -- sha256sum /config/data/jellyfin.db | cut -c1-64)"
  kubectl delete pod "$HELPER" -n "$NS" --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true
  kubectl scale "deploy/$DEP" -n "$NS" --replicas=1 >/dev/null
  timeout 600 kubectl rollout status "deploy/$DEP" -n "$NS" --timeout=590s >/dev/null
  gw_wait
}

# api <path>: authenticated GET (the header file $WORK/hdr is sent by gw_curl).
api() { gw_curl "https://$FQDN$1"; }
api_code() { gw_curl -o /dev/null -w '%{http_code}' "https://$FQDN$1"; }

# Check the effective container mount, not the claim's access mode: ReadOnlyMany
# alone does not make the filesystem read-only. Missing or ambiguous mounts fail.
held_media_mount() {
  local mode
  # shellcheck disable=SC2016  # an awk program
  mode=$(kubectl exec -n "$NS" "deploy/$DEP" -- awk '
    $5 == "/data/media" { split($6, o, ","); mode = o[1]; n++ }
    END { if (n == 1 && (mode == "ro" || mode == "rw")) print mode; else print "unknown" }
  ' /proc/self/mountinfo 2>/dev/null) || mode=unknown
  check jellyfin.hold.media-mount ro "$mode"
}

# Trigger files have their own comparison so a hold mismatch is not reported as
# ordinary state drift. In held mode, overlay exactly the files restore writes.
check_task_triggers() {
  local dir=$1 d=$2 sample=$3 empty_hash expected matched extra bad name
  awk 'substr($0, 67) ~ /^config\/ScheduledTasks\/.*\.js$/' "$dir/list-state.txt" >"$d/triggers.dump"
  awk 'substr($0, 67) ~ /^config\/ScheduledTasks\/.*\.js$/' "$d/pod-state.txt" >"$d/triggers.pod"
  task_ids "$dir" | sed 's#^#config/ScheduledTasks/#; s#$#.js#' >"$d/triggers.held-paths"
  empty_hash=$(printf '[]' | shasum -a 256 | cut -c1-64)
  awk -v h="$empty_hash" 'FILENAME == ARGV[1] { held[$0] = 1; print h "  " $0; next }
    !(substr($0, 67) in held)' "$d/triggers.held-paths" "$d/triggers.dump" >"$d/triggers.held"
  list_diff "$d/triggers.held" "$d/triggers.pod" >"$d/triggers.diff"

  if [ "$HOLD_TASKS" = 0 ]; then
    check tasks.trigger-files-match-dump 0 "$(list_diff "$d/triggers.dump" "$d/triggers.pod" | awk 'END { print NR+0 }')"
    if [ "$sample" = 1 ]; then
      # Flag the unsafe actual state, even if HOLD_TASKS=0 was requested.
      if [ -s "$d/triggers.held-paths" ] && [ ! -s "$d/triggers.diff" ]; then
        check tasks.held-while-sample-present yes yes
      else
        check tasks.held-while-sample-present yes no
      fi
    fi
    return
  fi

  bad=$(awk -v h="$empty_hash" 'FILENAME == ARGV[1] { held[$0] = 1; next }
    (substr($0, 67) in held) && substr($0, 1, 64) != h { bad++ }
    END {print bad+0}' "$d/triggers.held-paths" "$d/triggers.pod")
  expected=$(awk 'END {print NR+0}' "$d/triggers.held")
  matched=$(awk -v n="$expected" '$1 != "extra" {n--} END {print n}' "$d/triggers.diff")
  extra=$(awk '$1 == "extra" {n++} END {print n+0}' "$d/triggers.diff")
  echo "  task hold files in the copy (config/ScheduledTasks/<id>.js): $matched, of which not exactly []: $bad"
  check tasks.hold-files-are-empty-lists 0 "$bad"
  name=tasks.hold-files-match-restored-set
  if [ "$sample" = 1 ]; then name=tasks.held-while-sample-present; fi
  if [ "$extra" != 0 ]; then matched="$matched matched, $extra extra"; fi
  if [ ! -s "$d/triggers.held-paths" ]; then matched='no task history'; fi
  check "$name" "$expected" "$matched"
}

# NUL-delimit paths for xargs in the pod: whitespace, quotes and newlines in a
# filename are not separators. Only regular, readable files count as present.
# shellcheck disable=SC2016  # expanded by the container shell
LIBRARY_COUNT_SH='n=0; missing=0
  for p do
    n=$((n + 1))
    if ! [ -f "$p" ] || ! [ -r "$p" ]; then missing=$((missing + 1)); fi
  done
  printf "%s %s\n" "$n" "$missing"'
check_library_files() {
  local query expected counts n missing
  query="select distinct Path from BaseItems where IsFolder = 0
    and (Path glob '/data/media/*' or Path glob '/data/music/*')"
  if expected=$(sqlite3 -readonly "$1" "select count(*) from ($query)" 2>/dev/null) &&
    counts=$({ sqlite3 -readonly -json "$1" "$query" |
      python3 -I -c 'import json, sys
for row in json.loads(sys.stdin.read() or "[]"):
    path = row["Path"]
    if "\0" in path:
        sys.exit(1)
    sys.stdout.buffer.write(path.encode("utf-8") + b"\0")' |
      timeout 600 kubectl exec -i -n "$NS" "deploy/$DEP" -- xargs -0 -r -n 256 sh -c "$LIBRARY_COUNT_SH" _ |
      awk 'NF != 2 || $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ || $2 > $1 { bad=1 }
        { n+=$1; missing+=$2 } END { if (bad || n == 0) exit 1; print n, missing }'; } 2>/dev/null); then
    read -r n missing <<<"$counts"
    if [ "$n" = "$expected" ]; then
      echo "INFO mounted library: $n distinct file paths from the dump, $missing missing or unreadable"
    else
      missing="unavailable (checked $n of $expected paths)"
    fi
  else
    missing='unavailable (no paths or probe failed)'
  fi
  check library.dump-file-paths-missing 0 "$missing"
}

# A DNS or TLS timeout (or a broken exec) is not a blocked TCP connection.
probe_egress() {
  # shellcheck disable=SC2016 # the script expands in the pod
  timeout 20 kubectl exec -n "$NS" "deploy/$DEP" -- sh -c 'rc=0
    out=$(LC_ALL=C curl -q -sS --noproxy "*" --connect-timeout 3 --max-time 5 \
      -o /dev/null -w "%{time_connect}" "$1" 2>&1) || rc=$?
    case "$rc:$out" in
      0:*) echo open ;;
      28:*"Connection timed out"*0.000000|28:*"Failed to connect"*0.000000) echo closed ;;
      *) echo error ;;
    esac' _ "$1" </dev/null 2>/dev/null || echo error
}

cmd_verify() {
  local dir=${1:-} k exp act t e f n d line vol rel tag id mt sz sha ssha got lib live sample=0
  trap verify_exit EXIT
  source_validate_mode
  case $HOLD_TASKS in 0|1) ;; *) die 'HOLD_TASKS must be 0 or 1' ;; esac
  need kubectl ssh jq shasum awk python3 sqlite3 tar od
  for f in db.tar state.tar meta.tar dbsummary.txt summary.txt list-state.txt list-metadata.txt; do
    [ -f "$dir/$f" ] || die "missing required dump file $f (run dump first)"
  done
  if [ -e "$dir/sample.txt" ] || [ -e "$dir/sample-hashes.txt" ]; then
    [ -f "$dir/sample.txt" ] && [ -f "$dir/sample-hashes.txt" ] || die 'incomplete sample: need both sample.txt and sample-hashes.txt'
    sample=1
  fi
  VERIFY_T0=$(now)
  gw_setup "$FQDN" "$GATEWAY"
  d=$WORK
  mkdir -p "$d/dump" "$d/stateroot"

  if [ "$SOURCE_STOPPED" = 1 ]; then
    echo "# identity from the dump; the original must be exited"
    source_check_exited "$SRC_CONTAINER"
  else
    echo "# identity: version, and SHA-256 prefixes of the server Id and name, original vs copy (nothing else is printed)"
    src_info >"$d/src-info.txt"
  fi
  kubectl rollout status "deploy/$DEP" -n "$NS" --timeout=600s >/dev/null
  held_media_mount
  copy_info >"$d/copy-info.txt"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    for k in name.sha wizard; do
      check "identity.$k.copy-vs-dump" "$(kv "$k" "$dir/summary.txt")" "$(kv "$k" "$d/copy-info.txt")"
    done
  else
    for k in version id.sha name.sha wizard; do
      check "identity.$k.copy-vs-original" "$(kv "$k" "$d/src-info.txt")" "$(kv "$k" "$d/copy-info.txt")"
    done
  fi
  check identity.version.copy-vs-dump "$(kv version "$dir/summary.txt")" "$(kv version "$d/copy-info.txt")"
  check identity.id.copy-vs-dump "$(kv id.sha "$dir/summary.txt")" "$(kv id.sha "$d/copy-info.txt")"
  echo "  version: $(kv version "$d/copy-info.txt")"

  echo "# the dumped files are the ones recorded at dump time ($(cat "$dir/dumped-at.txt"))"
  tar -C "$d/dump" -xf "$dir/db.tar"
  for f in $DB_FILES; do
    exp=$(kv "file.$f" "$dir/dbsummary.txt")
    [ -n "$exp" ] || continue
    check "dump.file-sha256[$f]" "$exp" "$(shasum -a 256 <"$d/dump/$f" | cut -c1-64)"
  done
  check dump.tar-sha "$(kv tar.db.sha "$dir/summary.txt")" "$(h16 <"$dir/db.tar")"
  check dump.state-tar-sha "$(kv tar.state.sha "$dir/summary.txt")" "$(h16 <"$dir/state.tar")"
  check dump.meta-tar-sha "$(kv tar.meta.sha "$dir/summary.txt")" "$(h16 <"$dir/meta.tar")"
  check dump.metadata-list-sha "$(kv tree.metadata.sha "$dir/summary.txt")" "$(h16 <"$dir/list-metadata.txt")"
  check dump.state-list-sha "$(kv tree.state.sha "$dir/summary.txt")" "$(h16 <"$dir/list-state.txt")"
  db_summary "$d/dump" "$d/dump-summary.txt"
  # counts recorded at dump time (by the dump's own sqlite3) against counts now: independent of the build
  check dump.counts-vs-record "$(grep '^count\.' "$dir/summary.txt" | sed 's/^count\./rows./' | sort | h16)" \
    "$(grep '^rows\.' "$d/dump-summary.txt" | sed -E 's/,[0-9a-f]{16}$//' | sort | h16)"

  echo "# the copy's databases (read from the running pod, consistent copy), table by table against the dump"
  pod_dbs "$d/pod"
  echo "  consistent copy taken in $POD_DB_ATTEMPTS attempt(s)"
  db_summary "$d/pod" "$d/pod-summary.txt"
  while IFS='=' read -r k exp; do
    act=$(kv "$k" "$d/pod-summary.txt")
    case $k in
      integrity.*) check "$k" "$exp" "$act" ;;
      rows.*)
        t=${k#rows.}
        if [[ " $SELF_CHANGING " == *" $t "* ]]; then
          echo "INFO $k the copy changes this table by itself: dump rows,hash=$exp copy rows,hash=$act"
        else
          check "$k" "$exp" "$act"
        fi
        ;;
    esac
  done <"$d/dump-summary.txt"
  echo "  database files byte-identical to the dump (informational; the rows above decide): $(for f in data/jellyfin.db data/playback_reporting.db data/introskipper/introskipper-v2.db data/streamyfin_plugin.db; do if [ "$(shasum -a 256 <"$d/pod/$f" | cut -c1-64)" = "$(kv "file.$f" "$dir/dbsummary.txt")" ]; then echo -n "same "; else echo -n "different "; fi; done)"

  echo "# config, library definitions, plugin files and small state, by content hash, against the dump"
  # shellcheck disable=SC2086
  pod_hashes $STATE_TREE >"$d/pod-state.txt"
  list_diff "$dir/list-state.txt" "$d/pod-state.txt" >"$d/state-diff.txt"
  n=0
  while read -r k f; do
    [ -n "$k" ] || continue
    # shellcheck disable=SC2254
    case $f in
      $SELF_REWRITTEN_GLOB)
        if [ "$k" = changed ]; then
          tar -xOf "$dir/state.tar" "$f" >"$d/e.bin" 2>/dev/null || : >"$d/e.bin"
          kubectl exec -n "$NS" "deploy/$DEP" -- cat "/config/$f" >"$d/a.bin" 2>/dev/null || : >"$d/a.bin"
          echo "INFO $k $(sed -E 's#(ScheduledTasks)/.*#\1/<task id>#' <<<"$f"): task result rewritten by the app; changed keys: $(changed_keys "$d/e.bin" "$d/a.bin")"
        else
          echo "INFO $k $(sed -E 's#(ScheduledTasks)/.*#\1/<task id>#' <<<"$f")"
        fi
        ;;
      config/ScheduledTasks/*.js) ;; # compared separately below
      *)
        if [ "$k" = changed ]; then
          tar -xOf "$dir/state.tar" "$f" >"$d/e.bin" 2>/dev/null || : >"$d/e.bin"
          kubectl exec -n "$NS" "deploy/$DEP" -- cat "/config/$f" >"$d/a.bin" 2>/dev/null || : >"$d/a.bin"
          act=$(changed_keys "$d/e.bin" "$d/a.bin")
          # The plugin manager rewrites only the "description" of a plugin's meta.json at start.
          if [[ $f == plugins/*/meta.json && $act == "/description" ]]; then
            echo "INFO changed $(sed -E 's#^(plugins/)[^/]*#\1<plugin>#' <<<"$f"): rewritten by the plugin manager at start; changed keys: $act (values not printed)"
          else
            n=$((n + 1))
            echo "DIFF $k $f; changed keys: $act"
          fi
        else
          n=$((n + 1))
          echo "DIFF $k $f"
        fi
        ;;
    esac
  done <"$d/state-diff.txt"
  rm -f "$d/e.bin" "$d/a.bin"
  check_task_triggers "$dir" "$d" "$sample"
  check "state.files($(wc -l <"$dir/list-state.txt" | tr -d ' ') in the dump).unexpected-differences" 0 "$n"
  echo "# the metadata tree on the volume against the dump (paths hold names, so only counts are printed)"
  pod_hashes metadata >"$d/pod-meta.txt"
  check metadata.file-count "$(wc -l <"$dir/list-metadata.txt" | tr -d ' ')" "$(wc -l <"$d/pod-meta.txt" | tr -d ' ')"
  check metadata.tree-hash "$(h16 <"$dir/list-metadata.txt")" "$(h16 <"$d/pod-meta.txt")"
  check metadata.differing-files 0 "$(list_diff "$dir/list-metadata.txt" "$d/pod-meta.txt" | wc -l | tr -d ' ')"
  if [ "$sample" = 1 ]; then
    echo "# the library sample on the dev volumes against the hashes recorded when it was copied"
    # shellcheck disable=SC2016
    kubectl exec -n "$NS" "deploy/$DEP" -- sh -c 'cd /data && find media music -type f -print0 | xargs -0 -r -n 64 sha256sum | LC_ALL=C sort' | sed 's#^\(.\{64\}  \)\(media\|music\)/#\1\2/#' >"$d/pod-sample.txt"
    check sample.file-count "$(wc -l <"$dir/sample-hashes.txt" | tr -d ' ')" "$(wc -l <"$d/pod-sample.txt" | tr -d ' ')"
    check sample.tree-hash "$(h16 <"$dir/sample-hashes.txt")" "$(h16 <"$d/pod-sample.txt")"
  else
    echo 'INFO no dev sample: skip sample file count and tree hash, per-file whole and Range streams, and VERIFY_LONG; use a dumped poster without sample selection'
    check_library_files "$d/dump/data/jellyfin.db"
  fi
  echo "  pod view of the libraries (entry counts): movies=$(kubectl exec -n "$NS" "deploy/$DEP" -- sh -c 'ls /data/media/movies | wc -l') tv=$(kubectl exec -n "$NS" "deploy/$DEP" -- sh -c 'ls /data/media/tv | wc -l') youtube=$(kubectl exec -n "$NS" "deploy/$DEP" -- sh -c 'ls /data/media/youtube/shows | wc -l') music=$(kubectl exec -n "$NS" "deploy/$DEP" -- sh -c 'ls /data/music | wc -l')"

  echo "# through the Gateway $GATEWAY (verified TLS, mode=$MODE), no credential"
  check gw.health "Healthy" "$(gw_curl "https://$FQDN/health")"
  check gw.web-client-status "200" "$(gw_curl -L -o /dev/null -w '%{http_code}' "https://$FQDN/web/")"
  check gw.web-client-is-jellyfin "yes" "$(gw_curl -L "https://$FQDN/web/" | grep -q -i jellyfin && echo yes || echo no)"
  check gw.unauthenticated-rejected "401" "$(api_code /System/Info)"
  check gw.unauthenticated-users-rejected "401" "$(api_code /Users)"
  act=$(gw_curl -i --http1.1 -m 4 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
    -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "https://$FQDN/socket" 2>/dev/null | head -1 | tr -d '\r' || true)
  echo "  websocket upgrade without credential, first response line: $act"

  inject_key
  echo "# authenticated reads through the Gateway (header: Authorization: MediaBrowser Token=\"<key>\", read from a file in $WORK; never printed)"
  check gw.authenticated-system-info "200" "$(api_code /System/Info)"
  act=$(gw_curl -i --http1.1 -m 4 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
    -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "https://$FQDN/socket" 2>/dev/null | head -1 | tr -d '\r' || true)
  echo "  websocket upgrade with the header credential, first response line: $act"
  check gw.websocket-101 "101" "$(awk '{ print $2 }' <<<"$act")"
  check api.user-count "$(sqlite3 -readonly "$d/dump/data/jellyfin.db" 'select count(*) from Users')" "$(api /Users | jq 'length')"
  tar -C "$d/stateroot" -xf "$dir/state.tar" root
  for lib in "$d"/stateroot/root/default/*/; do
    printf '%s\t%s\n' "$(basename "$lib")" "$(for f in "$lib"*.mblink; do tr -d '\r\n' <"$f"; echo; done | LC_ALL=C sort | paste -sd, -)"
  done | LC_ALL=C sort >"$d/exp-libs.txt"
  api /Library/VirtualFolders | jq -r '.[] | [.Name, (.Locations | sort | join(","))] | @tsv' | LC_ALL=C sort >"$d/act-libs.txt"
  check api.libraries-count "$(wc -l <"$d/exp-libs.txt" | tr -d ' ')" "$(wc -l <"$d/act-libs.txt" | tr -d ' ')"
  check api.libraries-names-and-paths-hash "$(h16 <"$d/exp-libs.txt")" "$(h16 <"$d/act-libs.txt")"
  for e in Movie:Movies.Movie Series:TV.Series Season:TV.Season Episode:TV.Episode Audio:Audio.Audio MusicAlbum:Audio.MusicAlbum MusicArtist:Audio.MusicArtist; do
    t=${e%%:*}
    check "api.item-count[$t]" "$(sqlite3 -readonly "$d/dump/data/jellyfin.db" "select count(*) from BaseItems where Type like '%.${e#*:}'")" \
      "$(api "/Items?Recursive=true&IncludeItemTypes=$t&Limit=0" | jq '.TotalRecordCount')"
  done
  echo "  /System/Endpoint as seen by the copy for this Gateway request: $(api /System/Endpoint | jq -c '.')"

  if [ "$sample" = 1 ]; then
    echo "# sample entries: one media file each through the Gateway as an unmodified (static) stream, whole and with Range, against the source file"
    : >"$d/sample-items.tsv"
    while IFS=$'\t' read -r vol _ _ rel; do
      n=0
      while read -r sha f; do
        [ "$n" = 0 ] || break
        case $f in "$vol/$rel"/*) ;; *) continue ;; esac
        id=$(sqlite3 -readonly -separator $'\t' "$d/dump/data/jellyfin.db" "select Id, MediaType, Size from BaseItems where Path = '/data/${f//\'/\'\'}' and MediaType in ('Video','Audio') limit 1")
        [ -n "$id" ] || continue
        printf '%s\t%s\t%s\n' "$id" "$vol" "$f" >>"$d/sample-items.tsv"
        n=1
      done < <(sed -E 's/^(.{64})  /\1 /' "$dir/sample-hashes.txt")
      [ "$n" = 1 ] || echo "  INFO the entry $(printf %s "$vol/$rel" | h16) has no audio or video item (metadata only)"
    done <"$dir/sample.txt"
    while IFS=$'\t' read -r id mt sz vol f; do
      tag=$(printf %s "$f" | h16)
      case $vol in media) src="$SRC_MEDIA/media/${f#media/}" ;; *) src="$SRC_MUSIC/${f#music/}" ;; esac
      case $mt in Audio) url="/Audio/$id/stream?static=true" ;; *) url="/Videos/$id/stream?static=true" ;; esac
      # Source-side errors go nowhere: they would echo a file name.
      ssha=$(src_run sudo -n sha256sum "$src" 2>/dev/null | cut -c1-16)
      got=$(GW_MAX_TIME=1200 fetch_sum "https://$FQDN$url")
      check "media[$tag].whole.status" 200 "${got%% *}"
      check "media[$tag].whole.bytes" "$sz" "$(awk '{ print $2 }' <<<"$got")"
      check "media[$tag].whole.sha256" "$ssha" "$(awk '{ print $3 }' <<<"$got")"
      got=$(fetch_sum -H 'Range: bytes=1000-5999' "https://$FQDN$url")
      check "media[$tag].range.status" 206 "${got%% *}"
      # shellcheck disable=SC2016
      check "media[$tag].range.sha256(5000 bytes)" "$(src_run sudo -n sh -c 'tail -c +1001 "$1" | head -c 5000' _ "$src" 2>/dev/null | h16)" "$(awk '{ print $3 }' <<<"$got")"
    done <"$d/sample-items.tsv"
  fi

  echo "# one poster through the Gateway against the file in the dumped metadata tree"
  id=
  if [ "$sample" = 1 ]; then
    while IFS=$'\t' read -r vol _ _ rel; do
      p=$([ "$vol" = media ] && echo "/data/media/$rel" || echo "/data/music/$rel")
      line=$(sqlite3 -readonly -separator $'\t' "$d/dump/data/jellyfin.db" "select i.ItemId, i.Path from BaseItemImageInfos i join BaseItems b on b.Id = i.ItemId where i.ImageType = 0 and i.Path like '/config/metadata/%' and b.Path like '${p//\'/\'\'}%' limit 1")
      [ -z "$line" ] || { id=$line; break; }
    done <"$dir/sample.txt"
  fi
  [ -n "$id" ] || id=$(sqlite3 -readonly -separator $'\t' "$d/dump/data/jellyfin.db" "select ItemId, Path from BaseItemImageInfos where ImageType = 0 and Path like '/config/metadata/%' limit 1")
  f=${id#*$'\t'}
  id=${id%%$'\t'*}
  exp=$(awk -v p="${f#/config/}" '{ if (substr($0, 67) == p) print substr($0, 1, 16) }' "$dir/list-metadata.txt")
  got=$(fetch_sum "https://$FQDN/Items/$id/Images/Primary")
  check poster.status 200 "${got%% *}"
  check "poster.sha256($(awk '{ print $2 }' <<<"$got") bytes)" "$exp" "$(awk '{ print $3 }' <<<"$got")"

  if [ "$sample" = 1 ] && [ "${VERIFY_LONG:-0}" = 1 ]; then
    echo "# long stream (VERIFY_LONG=1): one direct stream held open for at least six minutes with data flowing"
    line=$(awk -F'\t' '$2 == "Video" && $3 >= 20000000 { print $3 "\t" $1 "\t" $4 "\t" $5 }' "$d/sample-items.tsv" | sort -n | head -1)
    [ -n "$line" ] || die "no sample video of at least 20 MB for the long stream"
    sz=${line%%$'\t'*}
    id=$(cut -f2 <<<"$line")
    f=$(cut -f4 <<<"$line")
    case $(cut -f3 <<<"$line") in media) src="$SRC_MEDIA/media/${f#media/}" ;; *) src="$SRC_MUSIC/${f#music/}" ;; esac
    t=$(now)
    got=$(GW_MAX_TIME=1500 fetch_sum --limit-rate "$((sz / 400 + 1))" "https://$FQDN/Videos/$id/stream?static=true")
    t=$(($(now) - t))
    check long.status 200 "${got%% *}"
    check long.sha256 "$(src_run sudo -n sha256sum "$src" 2>/dev/null | cut -c1-16)" "$(awk '{ print $3 }' <<<"$got")"
    echo "  held open for $t s ($sz bytes at about $((sz / 400 + 1)) bytes/s)"
    if [ "$t" -ge 360 ]; then check long.at-least-6-minutes yes yes; else check long.at-least-6-minutes yes "no($t s)"; fi
  fi

  if [ "$SOURCE_STOPPED" = 0 ]; then
    echo "# the original's live database now (a fresh consistent copy), against what was dumped; informational because people keep watching"
    mkdir -p "$d/live"
  fi
  if [ "$SOURCE_STOPPED" = 0 ] && stream_consistent "$d/live.tar" 6 src_dbstate src_dbtar "$SRC_DATA" data/jellyfin.db data/jellyfin.db-wal; then
    tar -C "$d/live" -xf "$d/live.tar"
    find "$d/live" -name '*-shm' -delete
    # An empty -wal lets Apple's sqlite3 open the copy with -readonly (see inject_key).
    [ -e "$d/live/data/jellyfin.db-wal" ] || : >"$d/live/data/jellyfin.db-wal"
    echo "  consistent copy of the original after $ATTEMPTS attempt(s)"
    for t in Users UserData ApiKeys Devices Permissions Preferences DisplayPreferences ActivityLogs BaseItems; do
      sqlite3 -readonly "$d/dump/data/jellyfin.db" "select * from \"$t\"" | LC_ALL=C sort >"$d/r1.txt"
      sqlite3 -readonly "$d/live/data/jellyfin.db" "select * from \"$t\"" | LC_ALL=C sort >"$d/r2.txt"
      live=$(wc -l <"$d/r2.txt" | tr -d ' ')
      echo "  INFO $t: rows in the dump $(sqlite3 -readonly "$d/dump/data/jellyfin.db" "select count(*) from \"$t\""), rows in the original now $(sqlite3 -readonly "$d/live/data/jellyfin.db" "select count(*) from \"$t\""), dumped rows no longer identical in the original $(comm -23 "$d/r1.txt" "$d/r2.txt" | wc -l | tr -d ' ') (lines: $live)"
    done
    rm -f "$d/r1.txt" "$d/r2.txt"
  elif [ "$SOURCE_STOPPED" = 0 ]; then
    die "could not get a consistent copy of the original: $STREAM_FAIL"
  fi
  echo "# verify took $(($(now) - VERIFY_T0)) s"
  # Prove the in-pod probe works locally before interpreting a blocked connection.
  local local_probe address_probe=not-probed name_probe=not-probed
  local_probe=$(probe_egress http://127.0.0.1:8096/health)
  check jellyfin.net.local-probe open "$local_probe"
  if [ "$local_probe" = open ]; then
    address_probe=$(probe_egress https://1.1.1.1/)
    name_probe=$(probe_egress https://example.com/)
  fi
  check jellyfin.net.public-address-is-blocked closed "$address_probe"
  check jellyfin.net.public-name-is-blocked closed "$name_probe"

  VERIFY_REPORTED=1
  if [ "$FAILS" -gt 0 ]; then
    echo "RESULT: $FAILS check(s) FAILED"
    exit 1
  fi
  echo "RESULT: all checks passed"
}

# Run only when executed, so that the file can be sourced for its helpers.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case ${1:-} in
    dump) source_dump cmd_dump "${2:-}" "exited:$SRC_CONTAINER" ;;
    restore) shift; cmd_restore "$@" ;;
    sample) shift; cmd_sample "$@" ;;
    verify) shift; cmd_verify "$@" ;;
    *) usage ;;
  esac
fi
