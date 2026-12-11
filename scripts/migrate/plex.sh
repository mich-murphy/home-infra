#!/usr/bin/env bash
# Plex migration (Compose project `plex`, namespace `plex`). Dump from docker-host
# (read-only), restore into the cluster KUBECONFIG points at, copy a small library sample
# to the dev cluster, and verify the copy.
#
#   MIGRATE_SOURCE_HOST=user@host plex.sh dump <dir>
#   plex.sh restore <dir>
#   MIGRATE_SOURCE_HOST=user@host plex.sh sample <dir>   # DEV ONLY
#   MIGRATE_SOURCE_HOST=user@host plex.sh verify <dir>
#
# What is carried from "Library/Application Support/Plex Media Server" on the config volume:
#   Plug-in Support/Databases   the library database and the blobs database, each with its
#                               -wal (both are in WAL mode); not the -shm (SQLite rebuilds it)
#   Preferences.xml             server identity, the plex.tv token and every setting
#   Preferences.json            carried as it is
#   Metadata/, Media/           artwork, bundles and media indexes (6.3 GiB); the copy has no
#                               internet to fetch them again
#   Plug-in Support/Data, Metadata Combination, Preferences   agent state and agent settings
#   Plug-in Support/Databases/Music Analysis 3   the music analysis index (not rebuilt offline)
#   Scanners/, Codecs/          downloaded detection models and codecs (and the codec device id)
#   Cache/<files>               only the files at the top level of Cache: the plex.tv account,
#                               sharing and subscription caches and the server certificate.
#                               Measured on the dev copy: without them an offline server
#                               reports claimed="0" and answers 401 or 403 to its own stored
#                               token on the admin paths; with them claimed="1" and 200.
# Not carried, recorded as counts in not-carried.txt (the Cache count is the whole directory):
# the directories below Cache/ (image transcodes), Logs/, Crash Reports/, Diagnostics/,
# Drivers/ (hardware transcoding drivers, downloaded again when needed), Updates/,
# Plug-in Support/Caches, the pid file, .LocalAdminToken (the server writes a new one), old
# Preferences.xml backups and the top-level .cache and shell history.
#
# Dump method: nothing is written on docker-host and nothing is stopped. Each database is
# read with its -wal in one `sudo tar` stream (https://www.sqlite.org/wal.html). A copy taken
# while a writer is active may be inconsistent (https://www.sqlite.org/howtocorrupt.html), so
# dump records size, mtime and SHA-256 of the files before and after the stream, retries until
# they are identical and the tar members have those hashes, and then runs PRAGMA
# integrity_check on a copy. The file trees are one stream per directory, accepted when the
# hashes of the tar's members equal a hash list taken on the source after it.
#
# The databases use Plex's own SQLite build (ICU collations, its own FTS tokenizer); a stock
# sqlite3 cannot check or read them fully. Every database read here therefore runs the image's
# "Plex SQLite": for the dump in a local container without network (Docker on this machine,
# the image pinned by digest), for the copy inside the running pod. Tables are compared by
# count and by sha3_query over their rows, both sides computed in the same verify run.
#
# Until cutover the copy has no internet and read-only library mounts. It holds the original's
# server identity and plex.tv token: with internet it would publish itself as the same server.
#
# DEVIATION (HOLD_SCANS=1, the default, applied by restore to the restored Preferences.xml
# only): the settings in HOLD_PREFS are switched off, so the copy neither scans its libraries
# by itself nor runs the nightly maintenance tasks. On the dev cluster the copy sees a sample
# of a few files; a scan would mark everything else as missing. UNDO at cutover: run restore
# with HOLD_SCANS=0 (the dumped Preferences.xml is then restored unchanged).
# SOURCE_STOPPED=1: stop plex, do not remove it; use for dump and verify.
set -euo pipefail
umask 077

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
# shellcheck source-path=SCRIPTDIR
. "$HERE/lib.sh"

NS=plex
KS=plex
APP=plex
PORT=32400
RUN_UID=1000
SRC_VOL=/var/lib/docker/volumes/plex-data/_data
PMS_REL="Library/Application Support/Plex Media Server"
SRC_PMS="$SRC_VOL/$PMS_REL"
POD_PMS="/config/$PMS_REL"
DBDIR="Plug-in Support/Databases"
DB_LIBRARY=com.plexapp.plugins.library.db
DB_BLOBS=com.plexapp.plugins.library.blobs.db
PSQL="/usr/lib/plexmediaserver/Plex SQLite"
UNITS="library blobs prefs"
# Directories carried besides Metadata/<each directory> and Media (one stream each).
SMALL_DIRS=("Plug-in Support/Data" "Plug-in Support/Metadata Combination" "Plug-in Support/Preferences" "Plug-in Support/Databases/Music Analysis 3" "Scanners" "Codecs")
NOT_CARRIED=("Cache" "Logs" "Crash Reports" "Diagnostics" "Drivers" "Updates" "Plug-ins" "Plug-in Support/Caches")
HOLD_SCANS=${HOLD_SCANS:-1}

usage() { die "usage: $0 dump <dir> | restore <dir> | sample <dir> | verify <dir>"; }
kv() { awk -F= -v k="$1" '$1 == k { print substr($0, length(k) + 2) }' "$2"; }
now() { date +%s; }
sha() { shasum -a 256 | cut -c1-64; }
h16() { shasum -a 256 | cut -c1-16; }
# Verify-only source read, retried once (SSH to docker-host times out now and then).
src_get() { src_run "$@" || { sleep 3; src_run "$@"; }; }

# unit_files <unit>: the files of one dump unit, one per line, relative to the Plex directory.
unit_files() {
  case $1 in
    library) printf '%s\n' "$DBDIR/$DB_LIBRARY" "$DBDIR/$DB_LIBRARY-wal" ;;
    blobs) printf '%s\n' "$DBDIR/$DB_BLOBS" "$DBDIR/$DB_BLOBS-wal" ;;
    prefs) printf '%s\n' Preferences.xml Preferences.json ;;
    *) die "unknown unit $1" ;;
  esac
}

# ---------------------------------------------------------------- Plex SQLite on the dump
# A local container of the Plex image, without network, holding the dumped databases on a
# tmpfs. Removed by the exit traps (it holds personal data).
DBC=
dumpdb_start() { # <image> <tar>...
  export DOCKER_HOST=${DOCKER_HOST:-unix://$HOME/.orbstack/run/docker.sock}
  DBC=plex-migrate-db-$$
  docker rm -fv "$DBC" >/dev/null 2>&1 || true
  docker run -d --name "$DBC" --network none --read-only \
    --tmpfs "/w:uid=$RUN_UID,gid=$RUN_UID,mode=0700,size=4g" --user "$RUN_UID:$RUN_UID" \
    --cap-drop ALL --security-opt no-new-privileges --entrypoint /bin/sleep "$1" 3600 >/dev/null
  cat "${@:2}" | docker exec -i "$DBC" tar -C /w -i -xf -
}
dumpdb_stop() {
  [ -z "$DBC" ] || docker rm -fv "$DBC" >/dev/null 2>&1 || true
  DBC=
}
# dumpdb_sql <sql>: run SQL on the dumped library database. The output can hold personal data.
dumpdb_sql() { docker exec "$DBC" "$PSQL" "/w/$DBDIR/$DB_LIBRARY" "$1"; }

# Runs in the Plex image (local container or the pod); $1 is the Databases directory. Prints
# <db>.integrity=, count.<db>.<table>= and sha.<db>.<table>= for every ordinary table (virtual
# tables are skipped: their content is in their shadow tables, which are ordinary tables).
# Counts and hashes of one database are read in one transaction.
ANALYZE_SH=$(cat <<'SH'
set -eu
cd "$1"
S="/usr/lib/plexmediaserver/Plex SQLite"
for pair in library:com.plexapp.plugins.library.db blobs:com.plexapp.plugins.library.blobs.db; do
  n=${pair%%:*}
  f=${pair#*:}
  if [ ! -f "$f" ]; then
    echo "$n.integrity=missing"
    continue
  fi
  echo "$n.integrity=$("$S" "$f" "PRAGMA integrity_check;" 2>&1 | head -3 | tr "\n" " " | sed "s/ *$//")"
  # One Plex SQLite process at a time, with retries: a pipeline of two that opened the same
  # WAL database at once failed once with "database is locked". No temp files (the local
  # container has a read-only root).
  tl=
  for try in 1 2 3 4 5; do
    if tl=$("$S" "$f" "select name from sqlite_master where type='table' and name not like 'sqlite_%' and sql not like 'CREATE VIRTUAL%' order by 1" 2>/dev/null) && [ -n "$tl" ]; then break; fi
    tl=
    sleep 2
  done
  if [ -z "$tl" ]; then
    echo "$n.tables=unreadable"
    continue
  fi
  sql=$(printf '%s\n' "$tl" | while IFS= read -r t; do
    echo "select 'count.$n.$t=' || count(*) from \"$t\";"
    echo "select 'sha.$n.$t=' || lower(substr(hex(sha3_query('select * from \"$t\"', 256)), 1, 16));"
  done)
  out=
  for try in 1 2 3 4 5; do
    out=$(printf 'BEGIN;\n%s\nCOMMIT;\n' "$sql" | "$S" "$f" 2>&1) || true
    case $out in *Error*) sleep 2 ;; *) break ;; esac
  done
  printf '%s\n' "$out"
done
SH
)
# analyze_dump <out>: needs dumpdb_start.
analyze_dump() {
  docker exec "$DBC" /bin/bash -c "$ANALYZE_SH" _ "/w/$DBDIR" >"$1"
  chmod 600 "$1"
}

# tar_hashes <tar>: "sha256  path" for regular files and "type  path" for other members,
# without extracting (the macOS filesystem is case-insensitive).
TAR_HASH_PY=$(cat <<'PY'
import hashlib, sys, tarfile
kinds = {tarfile.DIRTYPE: 'd', tarfile.SYMTYPE: 'l', tarfile.FIFOTYPE: 'p',
         tarfile.CHRTYPE: 'c', tarfile.BLKTYPE: 'b'}
with tarfile.open(sys.argv[1]) as t:
    for m in t:
        if m.isfile():
            h = hashlib.sha256()
            f = t.extractfile(m)
            for b in iter(lambda: f.read(1 << 20), b""):
                h.update(b)
            print(h.hexdigest() + "  " + m.name)
        else:
            # Older tarfile versions keep the trailing slash in GNU long directory names.
            # find lists these directory paths without it.
            name = m.name.rstrip('/') if m.isdir() else m.name
            print(kinds.get(m.type, '?') + "  " + name)
PY
)
tar_hashes() { python3 -I -c "$TAR_HASH_PY" "$1" | LC_ALL=C sort; }

# ---------------------------------------------------------------- dump
# src_state <file>...: "size mtime sha256 path" of each file. Reads only.
src_state() {
  # One read per consistency attempt; the surrounding loop owns retries.
  # shellcheck disable=SC2016  # expanded by the remote shell
  SOURCE_STOPPED=1 src_framed sudo -n sh -c 'cd "$1" || exit; shift; for f in "$@"; do
    if [ -e "$f" ]; then
      size=$(stat -c %s "$f") && mtime=$(stat -c %Y "$f") && sum=$(sha256sum <"$f") || exit 1
      printf "%s %s %s %s\n" "$size" "$mtime" "${sum%% *}" "$f" || exit 1
    else printf "absent %s\n" "$f" || exit 1; fi
  done; printf "%s\n" .complete' _ "$SRC_PMS" "$@"
}
# src_unittar <file>...: those of the files that exist, as one tar stream (read-only sudo tar).
src_unittar() {
  # shellcheck disable=SC2016
  src_run sudo -n sh -c 'cd "$1" && shift && n=$# && while [ "$n" -gt 0 ]; do f=$1; shift; [ -e "$f" ] && set -- "$@" "$f"; n=$((n - 1)); done; tar -cf - -- "$@"' _ "$SRC_PMS" "$@" 2>/dev/null
}

# fetch_unit <unit> <tar>: stream the unit until the files are identical before and after and
# the tar members have the recorded hashes. Sets ATTEMPTS and STATE.
fetch_unit() {
  local u=$1 out=$2 before after expected actual f files=()
  while IFS= read -r f; do files+=("$f"); done < <(unit_files "$u")
  ATTEMPTS=0
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
    ATTEMPTS=$((ATTEMPTS + 1))
    if before=$(src_state "${files[@]}") && [[ $before =~ ^[1-9][0-9]*\  ]] &&
      src_unittar "${files[@]}" >"$out.part" && tar_complete "$out.part" &&
      after=$(src_state "${files[@]}") && [ "$before" = "$after" ] &&
      expected=$(awk '$1 != "absent" { h=$3; sub(/^[^ ]+ [^ ]+ [^ ]+ /, ""); print h "  " $0 }' <<<"$before" | LC_ALL=C sort) &&
      actual=$(tar_hashes "$out.part") && [ "$expected" = "$actual" ]; then
      if ! chmod 600 "$out.part" || ! mv "$out.part" "$out"; then break; fi
      STATE=$before
      return 0
    fi
    [ "$SOURCE_STOPPED" = 0 ] || break
    log "$u: source read failed or a file changed (attempt $ATTEMPTS); retrying"
    sleep 5
  done
  rm -f "$out.part"
  return 1
}

# fetch_chunk <dir> <slug> <path>...: compare file hashes and non-file member types/paths
# with a source tree listing taken after the stream. Keep only file hashes in the .sha file.
fetch_chunk() {
  local d=$1 slug=$2 n members sorted
  shift 2
  for n in 1 2 3 4; do
    # Keep the stream and its matching listing in the same retry attempt.
    # shellcheck disable=SC2016
    if src_run sudo -n tar -C "$SRC_PMS" -cf - -- "$@" >"$d/$slug.tar.part" 2>/dev/null &&
      tar_complete "$d/$slug.tar.part" && tar_hashes "$d/$slug.tar.part" >"$d/$slug.members.part" &&
      members=$(SOURCE_STOPPED=1 src_framed sudo -n sh -c 'cd "$1" && shift &&
        find "$@" \( -type f -exec sha256sum {} + \) -o \( ! -type f -printf "%y  %p\n" \) && printf "%s\n" .complete' _ "$SRC_PMS" "$@") &&
      [ -n "$members" ] && sorted=$(printf '%s\n' "$members" | LC_ALL=C sort) &&
      [ "$(<"$d/$slug.members.part")" = "$sorted" ]; then
      awk 'length($1) == 64' "$d/$slug.members.part" >"$d/$slug.sha.part" || break
      rm -f "$d/$slug.members.part" || break
      chmod 600 "$d/$slug.tar.part" "$d/$slug.sha.part" || break
      mv "$d/$slug.tar.part" "$d/$slug.tar" || break
      if ! mv "$d/$slug.sha.part" "$d/$slug.sha"; then
        rm -f "$d/$slug.tar"
        break
      fi
      CHUNK_TRIES=$n
      return 0
    fi
    [ "$SOURCE_STOPPED" = 0 ] || break
    log "chunk: source read failed or a file changed (attempt $n); retrying"
    sleep 5
  done
  rm -f "$d/$slug.tar.part" "$d/$slug.sha.part" "$d/$slug.members.part"
  return 1
}

# src_identity: the original's /identity (its Compose healthcheck request), inside the container.
src_identity() { src_get docker exec "$APP" curl -fsS "http://127.0.0.1:$PORT/identity" 2>/dev/null | tr -d '\n'; }
xml_attr() { sed -n "s/.* $1=\"\\([^\"]*\\)\".*/\\1/p"; }

# Dump-only: parse the whole response rather than accepting attributes in an XML prefix.
dump_identity() {
  # shellcheck disable=SC2016
  src_framed bash -c 'docker exec "$@" && printf "\n%s\n" .complete' _ "$APP" curl -fsS "http://127.0.0.1:$PORT/identity" |
    python3 -I -c '
import hashlib, sys, xml.etree.ElementTree as ET
root = ET.parse(sys.stdin).getroot()
version = root.get("version", "")
ident = root.get("machineIdentifier", "")
if root.tag != "MediaContainer" or not version or any(c.isspace() for c in version) or not ident.strip():
    sys.exit(1)
print(version, hashlib.sha256(ident.encode()).hexdigest()[:16])
' 2>/dev/null
}

DUMP_DIR=
dump_cleanup() {
  trap - EXIT
  set +e
  dumpdb_stop
  [ -z "$DUMP_DIR" ] || rm -f "$DUMP_DIR"/*.part
}

cmd_dump() {
  local dir=${1:-} t0 u image ident version machine_hash slug p names name present existing=() tars=()
  [ -n "$dir" ] || usage
  need ssh shasum tar python3 docker
  mkdir -p "$dir"
  chmod 700 "$dir"
  DUMP_DIR=$dir
  trap dump_cleanup EXIT
  t0=$(now)
  if [ "$SOURCE_STOPPED" = 0 ]; then
    ident=$(dump_identity) || die 'incomplete /identity response from the original'
    read -r version machine_hash <<<"$ident"
  fi
  # shellcheck disable=SC2016
  image=$(src_framed bash -c 'docker inspect "$@" && printf "%s\n" .complete' _ "$APP" --format '{{.Config.Image}}') || die 'incomplete source image response'
  [[ -n $image && $image != *[[:space:]]* ]] || die 'invalid source image'
  rm -f -- "$dir/record.txt" || die 'could not invalidate the old completion record'
  : >"$dir/source-files.txt"
  : >"$dir/attempts.txt"
  for u in $UNITS; do
    log "$u: read-only sudo tar, state compared before and after"
    fetch_unit "$u" "$dir/$u.tar" || die "$u: no consistent copy after $ATTEMPTS attempts; run dump again"
    printf '%s\n' "$STATE" | awk '$1 == "absent" { print; next } { s = $1; m = $2; h = $3; sub(/^[^ ]+ [^ ]+ [^ ]+ /, ""); print $0 " size=" s " mtime=" m " sha256=" h }' >>"$dir/source-files.txt"
    echo "$u=$ATTEMPTS" >>"$dir/attempts.txt"
  done
  log "integrity_check, counts and row hashes with the image's Plex SQLite (local container, no network)"
  dumpdb_start "$image" "$dir/library.tar" "$dir/blobs.tar"
  analyze_dump "$dir/summary.txt.part"
  dumpdb_stop
  [ "$(grep -c -E '^(library|blobs)\.integrity=ok$' "$dir/summary.txt.part")" = 2 ] || die "integrity_check on the copy did not say ok for both databases"
  [ "$(grep -c -v -E '^((count|sha)\.(library|blobs)\.[A-Za-z0-9_]+=[0-9a-f]+|(library|blobs)\.integrity=ok)$' "$dir/summary.txt.part" || true)" = 0 ] || die "the analysis of the copy printed a line that is not a count or a hash; run dump again"
  awk -F= '
    /^count\./ { counts[substr($1, 7)]++; split($1, parts, /\./); db[parts[2]]++ }
    /^sha\./ { hashes[substr($1, 5)]++ }
    END {
      if (!db["library"] || !db["blobs"]) exit 1
      for (t in counts) if (counts[t] != 1 || hashes[t] != 1) exit 1
      for (t in hashes) if (counts[t] != 1) exit 1
    }' "$dir/summary.txt.part" || die 'incomplete database analysis'
  mv "$dir/summary.txt.part" "$dir/summary.txt"

  # The file trees: every directory of Metadata, Media, and the small directories together.
  # shellcheck disable=SC2016
  names=$(src_framed sudo -n bash -o pipefail -c 'cd "$1/Metadata" &&
    find -L . -mindepth 1 -maxdepth 1 -type d ! -name ".*" -printf "%f\n" | LC_ALL=C sort &&
    printf "%s\n" .complete' _ "$SRC_PMS") || die 'incomplete Metadata listing'
  if [ -n "$names" ]; then
    [ "$(grep -c -v -E '^[A-Za-z0-9][A-Za-z0-9 ._-]*$' <<<"$names" || true)" = 0 ] || die "a directory of Metadata has an unexpected name"
  fi
  : >"$dir/chunks.txt"
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    printf '%s\t%s\n' "metadata-$(tr 'A-Z ' 'a-z-' <<<"$name")" "Metadata/$name" >>"$dir/chunks.txt"
  done <<<"$names"
  printf '%s\t%s\n' media Media >>"$dir/chunks.txt"
  # The files at the top level of Cache (fixed names chosen by Plex), one row each.
  # shellcheck disable=SC2016
  names=$(src_framed sudo -n bash -o pipefail -c 'cd "$1/Cache" &&
    find . -maxdepth 1 -type f | sed "s#^\./##" && printf "%s\n" .complete' _ "$SRC_PMS") || die 'incomplete Cache listing'
  if [ -n "$names" ]; then
    [ "$(grep -c -v -E '^[A-Za-z0-9][A-Za-z0-9._-]*$' <<<"$names" || true)" = 0 ] || die "a file at the top level of Cache has an unexpected name"
    while IFS= read -r name; do printf '%s\t%s\n' cache "Cache/$name" >>"$dir/chunks.txt"; done <<<"$names"
  fi
  # shellcheck disable=SC2016
  present=$(src_framed sudo -n sh -c 'cd "$1" || exit; shift; for d in "$@"; do
    if [ -d "$d" ]; then printf "%s\n" "$d" || exit 1; fi
  done; printf "%s\n" .complete' _ "$SRC_PMS" "${SMALL_DIRS[@]}") || die 'incomplete small-directory listing'
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    printf '%s\t%s\n' small "$p" >>"$dir/chunks.txt"
  done <<<"$present"
  # shellcheck disable=SC2013  # the slugs are single words
  for slug in $(cut -f1 "$dir/chunks.txt" | awk '!seen[$0]++'); do
    existing=()
    while IFS= read -r p; do existing+=("$p"); done < <(awk -F'\t' -v s="$slug" '$1 == s { print $2 }' "$dir/chunks.txt")
    log "chunk: read-only sudo tar, members compared with a listing taken after it"
    fetch_chunk "$dir" "$slug" "${existing[@]}" || die "no consistent chunk copy; run dump again"
    echo "chunk.$slug=$CHUNK_TRIES" >>"$dir/attempts.txt"
    tars+=("$slug")
  done
  for slug in "${tars[@]}"; do cat "$dir/$slug.sha"; done | LC_ALL=C sort >"$dir/files.sha"

  # What stays behind on docker-host, as counts. Absent directories have zero counts.
  # shellcheck disable=SC2016
  src_framed sudo -n bash -o pipefail -c 'cd "$1" || exit; shift; for e in "$@"; do
    files=0 mib=0
    if [ -d "$e" ]; then
      files=$(find "$e" -type f | wc -l) && mib=$(du -sm "$e" | cut -f1) || exit 1
    fi
    printf "%s: files=%s mib=%s\n" "$e" "$files" "$mib" || exit 1
  done; count=$(find . -mindepth 1 -maxdepth 1 -printf . | wc -c) &&
    printf "other top-level entries of the Plex directory: %s\n" "$count" && printf "%s\n" .complete' _ "$SRC_PMS" "${NOT_CARRIED[@]}" >"$dir/not-carried.txt.part" || die 'incomplete excluded-file counts'
  awk -v dirs="$(IFS='|'; printf '%s' "${NOT_CARRIED[*]}")" '
    BEGIN { n = split(dirs, names, /[|]/) }
    NR <= n {
      prefix = names[NR] ": files="
      if (index($0, prefix) != 1 || substr($0, length(prefix) + 1) !~ /^[0-9]+ mib=[0-9]+$/) exit 1
    }
    NR == n + 1 && $0 !~ /^other top-level entries of the Plex directory: [0-9]+$/ { exit 1 }
    END { if (NR != n + 1) exit 1 }
    ' "$dir/not-carried.txt.part" || die 'invalid excluded-file counts'
  mv "$dir/not-carried.txt.part" "$dir/not-carried.txt"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    version=$(source_image_tag "$image") && [ -n "$version" ] || die 'cold dump requires a versioned source image'
    # /identity calls this machineIdentifier; Preferences uses the processed ID.
    machine_hash=$(tar -xOf "$dir/prefs.tar" Preferences.xml | python3 -I -c 'import hashlib, sys, xml.etree.ElementTree as ET; print(hashlib.sha256(ET.parse(sys.stdin).getroot().attrib["ProcessedMachineIdentifier"].encode()).hexdigest()[:16])' 2>/dev/null) || die 'could not derive Plex identity from archived preferences'
  fi
  {
    echo "dumped_at=$(date -u +%FT%TZ)"
    echo "image=$image"
    echo "version=$version"
    echo "machine-id.sha16=$machine_hash"
    for u in $UNITS; do echo "$u.tar.sha256=$(sha <"$dir/$u.tar")"; done
    for slug in "${tars[@]}"; do echo "$slug.tar.sha256=$(sha <"$dir/$slug.tar")"; done
    echo "files.sha.sha256=$(sha <"$dir/files.sha")"
    echo "files.count=$(wc -l <"$dir/files.sha" | tr -d ' ')"
    echo "files.bytes=$(for slug in "${tars[@]}"; do wc -c <"$dir/$slug.tar"; done | awk '{ s += $1 } END { print s }')"
    echo "tables=$(grep -c '^count\.' "$dir/summary.txt")"
  } >"$dir/record.txt.part"
  chmod 600 "$dir"/*
  mv "$dir/record.txt.part" "$dir/record.txt"
  log "dumped in $(($(now) - t0)) s; $(grep -E '^(version|files.count|files.bytes|tables)=' "$dir/record.txt" | tr '\n' ' ')"
}

# ---------------------------------------------------------------- restore
# Settings switched off on the copy while HOLD_SCANS=1 (see the header). The ids are the ones
# this version lists under /:/prefs or names in its binary.
HOLD_PREFS="ScheduledLibraryUpdatesEnabled=0 FSEventLibraryUpdatesEnabled=0 FSEventLibraryPartialScanEnabled=0 watchMusicSections=0 autoEmptyTrash=0
ButlerTaskRefreshLibraries=0 ButlerTaskRefreshLocalMedia=0 ButlerTaskRefreshPeriodicMetadata=0 ButlerTaskDeepMediaAnalysis=0 ButlerTaskUpgradeMediaAnalysis=0
ButlerTaskCleanOldBundles=0 ButlerTaskCleanOldCacheFiles=0 ButlerTaskGarbageCollectBlobs=0 ButlerTaskOptimizeDatabase=0 ButlerTaskBackupDatabase=0
ButlerTaskGenerateMediaIndexFiles=0 ButlerTaskRefreshEpgGuides=0
GenerateIntroMarkerBehavior=never GenerateCreditsMarkerBehavior=never GenerateVADBehavior=never GenerateAdMarkerBehavior=never GenerateBIFBehavior=never
GenerateChapterThumbBehavior=never LoudnessAnalysisBehavior=never MusicAnalysisBehavior=never"

# hold_prefs <in> <out> <name=value>...: write a copy of Preferences.xml with the attributes
# set. Prints attribute names only, never values.
HOLD_PY=$(cat <<'PY'
import sys
import xml.etree.ElementTree as ET
src, dst = sys.argv[1:3]
tree = ET.parse(src)
root = tree.getroot()
changed, added = [], []
for pair in sys.argv[3:]:
    k, v = pair.split("=", 1)
    if k not in root.attrib:
        added.append(k)
    elif root.attrib[k] != v:
        changed.append(k)
    root.set(k, v)
tree.write(dst, encoding="utf-8", xml_declaration=True)
with open(dst, "a") as f:
    f.write("\n")
print("scan hold: changed " + (" ".join(changed) or "none") + "; added " + (" ".join(added) or "none"))
PY
)

PREP=
STOPPED=0
RESTORE_POD=plex-restore
restore_state() {
  trap - EXIT
  set +e
  [ -z "$PREP" ] || rm -rf "$PREP"
  timeout 200 kubectl delete pod "$RESTORE_POD" -n "$NS" --ignore-not-found --wait=true >/dev/null 2>&1
  if [ "$STOPPED" = 1 ]; then
    log "resuming Flux and starting $APP"
    flux_resume "$KS"
    timeout 60 kubectl scale "deploy/$APP" -n "$NS" --replicas=1 >/dev/null
    timeout 330 kubectl rollout status "deploy/$APP" -n "$NS" --timeout=300s >&2
  fi
}
# rx <args>: run a command in the restore pod; rxi feeds it this script's stdin.
rx() { timeout 3600 kubectl exec -n "$NS" "$RESTORE_POD" -- "$@" </dev/null; }
rxi() { timeout 3600 kubectl exec -i -n "$NS" "$RESTORE_POD" -- "$@"; }
# Runs in a pod: "sha256  path" of every file in the directories (or single files) given after
# the base directory.
# shellcheck disable=SC2016  # expanded in the pod
VOL_HASH_SH='cd "$1" && shift && for d in "$@"; do [ -e "$d" ] && find "$d" -type f -exec sha256sum {} +; done; true'
# Runs in a pod: fold each -wal into its database and remove the -wal and -shm.
# shellcheck disable=SC2016
CHECKPOINT_SH='set -eu; cd "$1"; shift; for f in "$@"; do "/usr/lib/plexmediaserver/Plex SQLite" "$f" "PRAGMA wal_checkpoint(TRUNCATE);" >/dev/null; if [ -s "$f-wal" ]; then echo "$f-wal is not empty after the checkpoint" >&2; exit 1; fi; rm -f "$f-wal" "$f-shm"; done'

restore_pod_manifest() { # <image>
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $RESTORE_POD
  labels:
    app.kubernetes.io/name: $RESTORE_POD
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
      image: $1
      command: [/bin/sleep, "7200"]
      env:
        - name: TMPDIR
          value: /tmp
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: [ALL]
      volumeMounts:
        - name: config
          mountPath: /config
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: config
      persistentVolumeClaim:
        claimName: config
    - name: tmp
      emptyDir: {}
EOF
}

cmd_restore() {
  local dir=${1:-} f u slug image t0 want dirs=() setfiles=()
  [ -n "$dir" ] || usage
  for f in library.tar blobs.tar prefs.tar files.sha chunks.txt record.txt summary.txt; do
    [ -f "$dir/$f" ] || die "no complete dump in $dir ($f is missing; run dump first)"
  done
  need kubectl tar shasum python3
  # Parallel-run guard: the copy holds the original's server identity and plex.tv token.
  refuse_cutover_egress "$NS" restore
  t0=$(now)
  FAILS=0
  for u in $UNITS $(cut -f1 "$dir/chunks.txt" | awk '!seen[$0]++'); do
    check "dump.$u.tar-sha256" "$(kv "$u.tar.sha256" "$dir/record.txt")" "$(sha <"$dir/$u.tar")"
  done
  check dump.files.sha-sha256 "$(kv files.sha.sha256 "$dir/record.txt")" "$(sha <"$dir/files.sha")"
  [ "$FAILS" = 0 ] || die "a dump file does not match its record"
  while IFS= read -r f; do dirs+=("$f"); done < <(cut -f2 "$dir/chunks.txt")
  PREP=$(mktemp -d)
  chmod 700 "$PREP"
  trap restore_state EXIT
  mkdir "$PREP/p"
  tar -C "$PREP/p" -xf "$dir/prefs.tar"
  if [ "$HOLD_SCANS" = 1 ]; then
    # shellcheck disable=SC2086  # a word list of name=value pairs
    python3 -I -c "$HOLD_PY" "$PREP/p/Preferences.xml" "$PREP/held" $HOLD_PREFS
    mv "$PREP/held" "$PREP/p/Preferences.xml"
    echo "scan hold: on (deviation, see the header; undone with HOLD_SCANS=0)"
  else
    echo "scan hold: off (HOLD_SCANS=0); the dumped Preferences.xml is restored unchanged"
  fi
  chmod 600 "$PREP/p/Preferences.xml"
  for f in Preferences.xml Preferences.json; do
    if [ -f "$PREP/p/$f" ]; then setfiles+=("$f"); fi
  done
  COPYFILE_DISABLE=1 tar -C "$PREP/p" -cf "$PREP/prefs.tar" "${setfiles[@]}"
  want=$(cd "$PREP/p" && shasum -a 256 "${setfiles[@]}" | LC_ALL=C sort | sha)

  log "suspending Flux Kustomization $KS and stopping $APP"
  flux_suspend "$KS"
  STOPPED=1
  timeout 60 kubectl scale "deploy/$APP" -n "$NS" --replicas=0 >/dev/null
  timeout 200 kubectl wait --for=delete pod -l "app.kubernetes.io/name=$APP" -n "$NS" --timeout=180s >/dev/null
  image=$(timeout 60 kubectl get "deploy/$APP" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')
  timeout 200 kubectl delete pod "$RESTORE_POD" -n "$NS" --ignore-not-found --wait=true >/dev/null
  restore_pod_manifest "$image" | timeout 60 kubectl apply -n "$NS" -f - >/dev/null
  timeout 320 kubectl wait --for=condition=Ready "pod/$RESTORE_POD" -n "$NS" --timeout=300s >/dev/null
  rx find /config -mindepth 1 -delete
  rx mkdir -p "$POD_PMS"

  log "databases: untar, fold each -wal into its database with the image's Plex SQLite, compare with the dump"
  rxi tar -C "$POD_PMS" -o -xf - <"$dir/library.tar"
  rxi tar -C "$POD_PMS" -o -xf - <"$dir/blobs.tar"
  rx /bin/bash -c "$CHECKPOINT_SH" _ "$POD_PMS/$DBDIR" "$DB_LIBRARY" "$DB_BLOBS"
  rx /bin/bash -c "$ANALYZE_SH" _ "$POD_PMS/$DBDIR" >"$PREP/restored.sum"
  check "restore.databases(integrity, $(grep -c '^count\.' "$dir/summary.txt") tables by count and row hash)" "$(h16 <"$dir/summary.txt")" "$(h16 <"$PREP/restored.sum")"
  check restore.database-files-left "$DB_BLOBS $DB_LIBRARY" "$(rx ls -A "$POD_PMS/$DBDIR" | LC_ALL=C sort | paste -sd' ' -)"

  log "settings and the file trees ($(kv files.count "$dir/record.txt") files, $(($(kv files.bytes "$dir/record.txt") / 1048576)) MiB)"
  rxi tar -C "$POD_PMS" -o -xf - <"$PREP/prefs.tar"
  # shellcheck disable=SC2013  # the slugs are single words
  for slug in $(cut -f1 "$dir/chunks.txt" | awk '!seen[$0]++'); do
    rxi tar -C "$POD_PMS" -o -xf - <"$dir/$slug.tar"
  done
  # shellcheck disable=SC2016  # expanded in the pod
  check restore.settings-files-hash "$want" "$(rx sh -c 'cd "$1" && shift && sha256sum "$@"' _ "$POD_PMS" "${setfiles[@]}" | LC_ALL=C sort | sha)"
  check "restore.volume-hash-list($(wc -l <"$dir/files.sha" | tr -d ' ') files)" "$(sha <"$dir/files.sha")" "$(rx sh -c "$VOL_HASH_SH" _ "$POD_PMS" "${dirs[@]}" | LC_ALL=C sort | sha)"
  check restore.not-owned-by-the-run-user 0 "$(rx sh -c "find /config -mindepth 1 ! -user $RUN_UID | wc -l" | tr -d ' ')"
  if [ "$FAILS" -gt 0 ]; then die "restore: $FAILS check(s) FAILED"; fi
  log "restore finished in $(($(now) - t0)) s; $APP starts when the trap scales it back up"
}

# ---------------------------------------------------------------- sample (dev only)
# The dev cluster cannot reach TrueNAS. Its stand-in for the two library mounts holds the
# smallest files of each library folder, at the paths the dumped database stores, so the copy
# can open and stream real files. The selection is read from the dump; file names are written
# only to <dir>/sample.txt (mode 600).
# Directory times matter. Measured on the dev copy: after the stand-in's directories were
# created anew (newer than the items' last refresh), the first detail request for each video
# item made the server refresh it (refreshed_at, artwork fields and tags rewritten; 45 s per
# item without internet). sample therefore gives every directory the time it has on the
# source (<dir>/sample-dirtimes.txt), and verify makes its per-file requests only when those
# times are in place.
SAMPLE_NS=plex-sample
# Runs in a pod, the list "<mtime>\t<directory>" on stdin: the same list with the times the pod
# sees below the base directory given as the first argument (/data/... is mapped onto it).
# shellcheck disable=SC2016  # expanded in the pod
DIRTIMES_SH='while IFS="$(printf "\t")" read -r t d; do printf "%s\t%s\n" "$(stat -c %Y "$1${d#/data}" 2>/dev/null)" "$d"; done'
DEV_MEDIA_HOSTPATH=/var/lib/dev-volumes/plex-media
DEV_MUSIC_HOSTPATH=/var/lib/dev-volumes/plex-music
SRC_MEDIA=/mnt/data/media
SRC_MUSIC=/mnt/music
SAMPLE_MAX_MIB=${SAMPLE_MAX_MIB:-1300}
# How many of the smallest files of each library folder: 1, and 2 below /data/music.
sample_n() { case $1 in /data/music | /data/music/*) echo 2 ;; *) echo 1 ;; esac; }

# sample_select <roots file>: needs dumpdb_start. Prints one line per selected file:
# "<part id>\t<metadata item id>\t<bytes>\t<path>".
sample_select() {
  local root n
  while IFS= read -r root; do
    [[ "$root" =~ ^/data/(media|music)(/[A-Za-z0-9._-]+)*$ ]] || die "a library folder is outside /data/media and /data/music, or has an unexpected name"
    n=$(sample_n "$root")
    docker exec "$DBC" "$PSQL" -separator "$(printf '\t')" "/w/$DBDIR/$DB_LIBRARY" \
      "select p.id, m.metadata_item_id, p.size, p.file from media_parts p join media_items m on m.id = p.media_item_id join section_locations l on l.id = m.section_location_id where l.root_path = '$root' and p.size > 0 and p.deleted_at is null and p.file like l.root_path || '/%' order by p.size, p.id limit $n" </dev/null
  done <"$1"
}

SAMPLE_CLEAN=0
sample_cleanup() {
  trap - EXIT
  set +e
  dumpdb_stop
  if [ "$SAMPLE_CLEAN" = 1 ]; then
    timeout 180 kubectl delete namespace "$SAMPLE_NS" --ignore-not-found --wait=true >/dev/null 2>&1
  fi
}
sx() { timeout 1800 kubectl exec -n "$SAMPLE_NS" sample -- "$@" </dev/null; }

sample_pod_manifest() { # <image>
  cat <<EOF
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
  enableServiceLinks: false
  restartPolicy: Never
  securityContext:
    runAsUser: 0
  containers:
    - name: sh
      image: $1
      command: [/bin/sleep, "7200"]
      volumeMounts:
        - {name: media, mountPath: /dest/media}
        - {name: music, mountPath: /dest/music}
  volumes:
    - name: media
      hostPath: {path: $DEV_MEDIA_HOSTPATH, type: DirectoryOrCreate}
    - name: music
      hostPath: {path: $DEV_MUSIC_HOSTPATH, type: DirectoryOrCreate}
EOF
}

cmd_sample() {
  local dir=${1:-} f image n total vol root src file rels=()
  [ -n "$dir" ] || usage
  for f in library.tar record.txt; do [ -f "$dir/$f" ] || die "no dump in $dir ($f is missing; run dump first)"; done
  need kubectl ssh tar shasum docker
  timeout 60 kubectl get secret dev-ca -n cert-manager >/dev/null 2>&1 || die "refusing to run: this is not the dev cluster (no dev-ca secret)"
  FAILS=0
  trap sample_cleanup EXIT
  dumpdb_start "$(kv image "$dir/record.txt")" "$dir/library.tar"
  dumpdb_sql "select root_path from section_locations order by 1" >"$dir/sample-roots.txt"
  sample_select "$dir/sample-roots.txt" >"$dir/sample.txt"
  dumpdb_stop
  chmod 600 "$dir/sample.txt" "$dir/sample-roots.txt"
  n=$(wc -l <"$dir/sample.txt" | tr -d ' ')
  [ "$n" -gt 0 ] || die "the dump names no files"
  [ "$(awk -F'\t' 'NF != 4' "$dir/sample.txt" | wc -l | tr -d ' ')" = 0 ] || die "a selected path holds a tab or a line break"
  total=$(awk -F'\t' '{ s += $3 } END { printf "%.0f\n", s }' "$dir/sample.txt")
  [ "$total" -le $((SAMPLE_MAX_MIB * 1048576)) ] || die "the sample is $((total / 1048576)) MiB, over the budget of $SAMPLE_MAX_MIB MiB (SAMPLE_MAX_MIB)"
  log "sample: $n files, $((total / 1048576)) MiB (budget $SAMPLE_MAX_MIB MiB); the names are only in $dir/sample.txt"

  image=$(timeout 60 kubectl get "deploy/$APP" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')
  SAMPLE_CLEAN=1
  timeout 180 kubectl delete namespace "$SAMPLE_NS" --ignore-not-found --wait=true >/dev/null
  # A short-lived privileged namespace: the dev volumes are root-owned hostPaths. A new
  # namespace has no default service account for a moment, so the apply is retried.
  for _ in $(seq 1 30); do
    if sample_pod_manifest "$image" | timeout 60 kubectl apply -f - >/dev/null 2>&1; then break; fi
    sleep 1
  done
  timeout 320 kubectl wait --for=condition=Ready pod/sample -n "$SAMPLE_NS" --timeout=300s >/dev/null
  sx find /dest/media /dest/music -mindepth 1 -delete
  # Every library folder exists, also one the sample puts no file in.
  while IFS= read -r root; do sx mkdir -p "/dest/${root#/data/}"; done <"$dir/sample-roots.txt"
  : >"$dir/sample-source-hashes.txt"
  : >"$dir/sample-dirtimes.txt"
  for vol in media music; do
    if [ "$vol" = media ]; then src=$SRC_MEDIA; else src=$SRC_MUSIC; fi
    rels=()
    while IFS= read -r file; do rels+=("${file#/data/"$vol"/}"); done < <(awk -F'\t' -v p="/data/$vol/" 'index($4, p) == 1 { print $4 }' "$dir/sample.txt")
    [ "${#rels[@]}" -gt 0 ] || continue
    log "copying ${#rels[@]} file(s) into the $vol stand-in (read-only sudo tar on the source)"
    src_run sudo -n tar -C "$src" -cf - -- "${rels[@]}" 2>/dev/null | timeout 1800 kubectl exec -i -n "$SAMPLE_NS" sample -- tar -C "/dest/$vol" --no-same-owner -xf -
    # shellcheck disable=SC2016  # expanded by the remote shell
    src_run sudo -n sh -c 'cd "$1" && shift && sha256sum -- "$@"' _ "$src" "${rels[@]}" 2>/dev/null | sed "s#^\\(.\\{64\\}  \\)#\\1/data/$vol/#" >>"$dir/sample-source-hashes.txt"
    # The time of every directory above the copied files, as the source has it.
    # shellcheck disable=SC2016  # expanded by the remote shell
    src_run sudo -n sh -c 'cd "$1" && shift && { echo .; for f in "$@"; do d=$(dirname "$f"); while [ "$d" != . ]; do echo "$d"; d=$(dirname "$d"); done; done; } | sort -u | while IFS= read -r d; do printf "%s\t%s\n" "$(stat -c %Y "$d")" "$d"; done' _ "$src" "${rels[@]}" 2>/dev/null |
      awk -F'\t' -v p="/data/$vol" '{ if ($2 == ".") print $1 "\t" p; else print $1 "\t" p "/" $2 }' >>"$dir/sample-dirtimes.txt"
  done
  [ -s "$dir/sample-dirtimes.txt" ] || die "no directory times were read from the source"
  # tar created the directories with the time of this copy: set the source's times (see above).
  # shellcheck disable=SC2016  # expanded in the pod
  timeout 300 kubectl exec -i -n "$SAMPLE_NS" sample -- sh -c 'while IFS="$(printf "\t")" read -r t d; do touch -d "@$t" "/dest${d#/data}"; done' <"$dir/sample-dirtimes.txt"
  LC_ALL=C sort -o "$dir/sample-source-hashes.txt" "$dir/sample-source-hashes.txt"
  sx sh -c 'cd /dest && find media music -type f -exec sha256sum {} +' | sed 's#^\(.\{64\}  \)#\1/data/#' | LC_ALL=C sort >"$dir/sample-hashes.txt"
  chmod 600 "$dir/sample-source-hashes.txt" "$dir/sample-hashes.txt" "$dir/sample-dirtimes.txt"
  check sample.files-in-the-stand-in "$n" "$(wc -l <"$dir/sample-hashes.txt" | tr -d ' ')"
  check sample.hashes-equal-the-source "$(sha <"$dir/sample-source-hashes.txt")" "$(sha <"$dir/sample-hashes.txt")"
  check sample.paths-are-the-selected-ones "$(awk -F'\t' '{ print $4 }' "$dir/sample.txt" | LC_ALL=C sort | sha)" "$(cut -c67- "$dir/sample-hashes.txt" | LC_ALL=C sort | sha)"
  # shellcheck disable=SC2016  # expanded in the pod
  check sample.bytes "$total" "$(sx sh -c 'find /dest/media /dest/music -type f -exec stat -c %s {} + | awk "{ s += \$1 } END { printf \"%.0f\\n\", s }"')"
  check sample.library-folders-present "$(wc -l <"$dir/sample-roots.txt" | tr -d ' ')" "$(while IFS= read -r root; do sx test -d "/dest/${root#/data/}" && echo y; done <"$dir/sample-roots.txt" | wc -l | tr -d ' ')"
  check sample.not-readable-by-others 0 "$(sx sh -c 'find /dest/media /dest/music \( -type f ! -perm -004 \) -o \( -type d ! -perm -005 \) | wc -l' | tr -d ' ')"
  check "sample.directory-times-equal-the-source($(wc -l <"$dir/sample-dirtimes.txt" | tr -d ' ') directories)" "$(sha <"$dir/sample-dirtimes.txt")" "$(timeout 300 kubectl exec -i -n "$SAMPLE_NS" sample -- sh -c "$DIRTIMES_SH" _ /dest <"$dir/sample-dirtimes.txt" | sha)"
  if [ "$FAILS" -gt 0 ]; then die "sample: $FAILS check(s) FAILED"; fi
  log "sample finished"
}

# ---------------------------------------------------------------- verify
# Tables the server rewrites by itself while it runs, measured on the dev copy: it prunes old
# activities rows, adds bandwidth statistics and stamps the agent provider rows (uri, online,
# updated_at) at every start, and stamps updated_at on one play queue about two minutes after a
# start. They are reported as INFO; every other table must equal the dump.
VOLATILE="library.activities library.statistics_bandwidth library.metadata_agent_provider_groups library.metadata_agent_providers library.play_queues"
# Of those, the tables where only some columns are stamped (table:columns): the other columns
# must equal the dump.
VOLATILE_PARTS="play_queues:updated_at metadata_agent_provider_groups:updated_at metadata_agent_providers:uri,online,updated_at"
# Preferences.xml attributes that must equal the dump, whatever else the server rewrites.
PREF_IDENTITY="MachineIdentifier ProcessedMachineIdentifier AnonymousMachineIdentifier PlexOnlineToken PlexOnlineUsername PlexOnlineMail FriendlyName CertificateUUID customConnections TranscoderTempDirectory PublishServerOnPlexOnlineKey AcceptedEULA"
# Preferences.xml attributes the server rewrites by itself (INFO).
PREF_VOLATILE=""
# Butler tasks that must be off while the scan hold is on (names as /butler lists them,
# without the ButlerTask prefix some carry).
HELD_TASKS="RefreshLibraries RefreshLocalMedia RefreshPeriodicMetadata DeepMediaAnalysis UpgradeMediaAnalysis LoudnessAnalysis GenerateIntroMarkers GenerateCreditsMarkers GenerateVoiceActivity GenerateAdMarkers GenerateChapterThumbs GenerateMediaIndexFiles BackupDatabase OptimizeDatabase CleanOldBundles CleanOldCacheFiles GarbageCollectBlobs RefreshEpgGuides"

# prefs_cmp <dump xml> <pod xml> <hold 0|1> <identity names> <volatile names> <name=value>...
# Prints identity=, held=, unexpected= and rewritten= lines: counts and attribute names only.
PREFS_CMP_PY=$(cat <<'PY'
import sys
import xml.etree.ElementTree as ET
d = ET.parse(sys.argv[1]).getroot().attrib
p = ET.parse(sys.argv[2]).getroot().attrib
hold = sys.argv[3] == "1"
ident = sys.argv[4].split()
vol = set(sys.argv[5].split())
pairs = dict(x.split("=", 1) for x in sys.argv[6:])
print("identity=%d/%d" % (sum(1 for k in ident if k in d and d.get(k) == p.get(k)), len(ident)))
print("held=%d/%d" % (sum(1 for k, v in pairs.items() if p.get(k) == v), len(pairs)))
skip = set(pairs) if hold else set()
diff = sorted(k for k in set(d) | set(p) if k not in skip and d.get(k) != p.get(k))
print("unexpected=" + " ".join(k for k in diff if k not in vol))
print("rewritten=" + " ".join(k for k in diff if k in vol))
PY
)

verify_cleanup() {
  trap - EXIT
  set +e
  dumpdb_stop
  [ -z "$WORK" ] || rm -rf "$WORK"
}
px() { timeout 900 kubectl exec -n "$NS" "deploy/$APP" -- "$@" </dev/null; }
gw_code() { gw_curl -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || true; }
gw_json() { # <jq filter> <curl args...>
  local f=$1
  shift
  { gw_curl "$@" 2>/dev/null | jq -r "$f" 2>/dev/null; } || true
}
# pod_curl <curl args...>: the HTTP status from the image's own curl (000 = no connection).
pod_curl() { kubectl exec -n "$NS" "deploy/$APP" -- curl -q -s -o /dev/null -m 5 -w '%{http_code}' "$@" 2>/dev/null </dev/null || true; }
# api_total <path and query>: the number of items a listing reports, without fetching them.
api_total() { gw_json '.MediaContainer | (.totalSize // .size)' "$U$1"; }
ident_line() { echo "$(xml_attr version <<<"$1") $(xml_attr claimed <<<"$1") $(xml_attr machineIdentifier <<<"$1" | tr -d '\n' | h16)"; }

cmd_verify() {
  local dir=${1:-} f u t0 got want ident e sec typ n bad vol t k v listed enabled i part item bytes file meta key thumb h kq dirs=() paths=() dsum csum sep="','"
  [ -n "$dir" ] || usage
  for f in library.tar blobs.tar prefs.tar files.sha chunks.txt record.txt summary.txt; do
    [ -f "$dir/$f" ] || die "no complete dump in $dir ($f is missing; run dump first)"
  done
  need kubectl ssh jq shasum tar awk python3 docker
  FAILS=0
  t0=$(now)
  gw_setup plex.local.elmurphy.com media
  trap verify_cleanup EXIT
  U=https://$GW_HOST
  dsum="$WORK/dump.sum"
  csum="$WORK/copy.sum"
  echo "flux Kustomization $KS spec.suspend=$(kubectl get ks "$KS" -n flux-system -o jsonpath='{.spec.suspend}')"
  check namespace.pod-security-enforce restricted "$(kubectl get ns "$NS" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')"
  echo "INFO before cutover: cutover egress policies applied in $NS: $(kubectl get ciliumnetworkpolicy -n "$NS" -o name | grep -c egress-internet || true)"

  echo "# the dump files against their record"
  for u in $UNITS $(cut -f1 "$dir/chunks.txt" | awk '!seen[$0]++'); do
    check "dump.$u.tar-sha256" "$(kv "$u.tar.sha256" "$dir/record.txt")" "$(sha <"$dir/$u.tar")"
  done
  check dump.files.sha-sha256 "$(kv files.sha.sha256 "$dir/record.txt")" "$(sha <"$dir/files.sha")"

  got=$(kubectl get "deploy/$APP" -n "$NS" -o jsonpath='{.status.readyReplicas}')
  check ready-replicas 1 "$got"
  if [ "$got" != 1 ]; then
    echo "INFO $APP is not running: the other checks are skipped"
    echo "RESULT: $FAILS check(s) FAILED"
    exit 1
  fi
  check route.accepted-at-current-generation "True True yes" "$(kubectl get httproute "$APP" -n "$NS" -o json | jq -r '. as $r | .status.parents[0].conditions as $c | "\($c[] | select(.type == "Accepted") | .status) \($c[] | select(.type == "ResolvedRefs") | .status) \(if ([$c[].observedGeneration] | min) == $r.metadata.generation then "yes" else "no" end)"')"
  check persistence.config-is-on-its-claim yes "$(on_claim "$NS" "deploy/$APP" "$POD_PMS" config)"
  check persistence.transcode-is-on-its-claim yes "$(on_claim "$NS" "deploy/$APP" /transcode transcode)"
  # shellcheck disable=SC2016  # expanded in the pod
  check "security.process(uid gid)" "$RUN_UID $RUN_UID" "$(px sh -c 'echo "$(id -u) $(id -g)"' 2>/dev/null || true)"

  echo "# image and the original (docker inspect, and its healthcheck request inside the container)"
  want=$(kv image "$dir/record.txt")
  check image.copy-equals-original-at-dump "$want" "$(kubectl get "deploy/$APP" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')"
  check image.original-now-equals-dump "$want" "$(src_get docker inspect "$APP" --format '{{.Config.Image}}')"
  want="$(kv version "$dir/record.txt") 1 $(kv machine-id.sha16 "$dir/record.txt")"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    source_check_exited "$APP"
  else
    ident=$(src_identity || true)
    check "original.identity(version claimed machine-id-hash)" "$want" "$(ident_line "$ident")"
  fi

  echo "# through the Gateway (verified TLS, mode=$MODE)"
  rm -f "$WORK/hdr"
  # After a restart the Gateway answers 503 until the pod is ready (checked above): 24 tries.
  for n in $(seq 1 24); do
    [ "$(gw_code "$U/identity")" = 200 ] && break
    sleep 5
  done
  check "gw.without-a-token(identity web sections root)" "200 200 401 401" "$(gw_code "$U/identity") $(gw_code "$U/web/index.html") $(gw_code "$U/library/sections") $(gw_code "$U/")"
  ident=$({ gw_curl "$U/identity" 2>/dev/null || true; } | tr -d '\n')
  check "gw.identity(version claimed machine-id-hash)" "$want" "$(ident_line "$ident")"

  echo "# the copy's stored plex.tv token goes to a mode-600 header file, removed on exit; the copy is offline"
  { px xmlstarlet sel -T -t -v '/Preferences/@PlexOnlineToken' "$POD_PMS/Preferences.xml" 2>/dev/null || true; } | tr -d '\r\n' >"$WORK/tok"
  { printf 'X-Plex-Token: '; cat "$WORK/tok"; printf '\nAccept: application/json\n'; } >"$WORK/hdr"
  check token.stored yes "$(if [ -s "$WORK/tok" ]; then echo yes; else echo no; fi)"
  check "gw.with-the-stored-token(root sections accounts butler prefs)" "200 200 200 200 200" "$(gw_code "$U/") $(gw_code "$U/library/sections") $(gw_code "$U/accounts") $(gw_code "$U/butler") $(gw_code "$U/:/prefs")"
  echo "INFO plex.tv state as the offline copy reports it: $(gw_json '(.MyPlex // .) | "signInState=\(.signInState) mappingState=\(.mappingState) subscriptionActive=\(.subscriptionActive)"' "$U/myplex/account")"

  echo "# settings: Preferences.xml in the pod against the dumped one (attribute names only)"
  mkdir "$WORK/x"
  tar -xOf "$dir/prefs.tar" Preferences.xml >"$WORK/x/dump.xml"
  { px cat "$POD_PMS/Preferences.xml" 2>/dev/null || true; } >"$WORK/x/pod.xml"
  # shellcheck disable=SC2086  # a word list of name=value pairs
  python3 -I -c "$PREFS_CMP_PY" "$WORK/x/dump.xml" "$WORK/x/pod.xml" "$HOLD_SCANS" "$PREF_IDENTITY" "$PREF_VOLATILE" $HOLD_PREFS >"$WORK/prefs.cmp" 2>/dev/null || true
  rm -rf "$WORK/x"
  # shellcheck disable=SC2086
  n=$(set -- $PREF_IDENTITY; echo $#)
  check prefs.identity-attributes-equal-the-dump "$n/$n" "$(kv identity "$WORK/prefs.cmp")"
  check prefs.other-attributes-differing "" "$(kv unexpected "$WORK/prefs.cmp")"
  echo "INFO attributes the server rewrote by itself: $(kv rewritten "$WORK/prefs.cmp")"
  gw_curl "$U/:/prefs" >"$WORK/prefs.json" 2>/dev/null || true
  check "prefs.server-reports(TranscoderTempDirectory customConnections)" "/transcode https://plex.local.elmurphy.com:443" "$(jq -r '[.MediaContainer.Setting[] | select(.id == "TranscoderTempDirectory" or .id == "customConnections")] | sort_by(.id) | map(.value) | join(" ")' "$WORK/prefs.json" 2>/dev/null || true)"
  enabled=$(gw_json '[.ButlerTasks.ButlerTask[] | select(.enabled) | .name] | sort | join(" ")' "$U/butler")
  listed=$(gw_json '.ButlerTasks.ButlerTask | length' "$U/butler")
  if [ "$HOLD_SCANS" = 1 ]; then
    # shellcheck disable=SC2086
    n=$(set -- $HOLD_PREFS; echo $#)
    check prefs.held-settings-in-the-file "$n/$n" "$(kv held "$WORK/prefs.cmp")"
    bad=
    i=0
    for e in $HOLD_PREFS; do
      k=${e%%=*}
      v=${e#*=}
      [ "$v" != 0 ] || v=false
      got=$(jq -r --arg k "$k" '.MediaContainer.Setting[] | select(.id == $k) | .value | tostring' "$WORK/prefs.json" 2>/dev/null || true)
      [ -n "$got" ] || continue
      i=$((i + 1))
      [ "$got" = "$v" ] || bad="$bad $k"
    done
    check "hold.settings-the-server-reports-not-held($i reported)" "" "${bad# }"
    bad=
    for t in $enabled; do
      case " $HELD_TASKS " in *" ${t#ButlerTask} "*) bad="$bad $t" ;; esac
    done
    check "hold.held-butler-tasks-enabled(${listed:-0} tasks listed)" "" "${bad# }"
  else
    echo "INFO the scan hold is off (HOLD_SCANS=0): settings held on the file $(kv held "$WORK/prefs.cmp")"
  fi
  echo "INFO butler tasks enabled: $enabled"

  echo "# databases: the copy read in the running pod against the dump, both with the image's Plex SQLite in this run"
  dumpdb_start "$(kv image "$dir/record.txt")" "$dir/library.tar" "$dir/blobs.tar"
  analyze_dump "$dsum"
  check db.dump-integrity-counts-and-hashes-vs-record "$(h16 <"$dir/summary.txt")" "$(h16 <"$dsum")"
  { px /bin/bash -c "$ANALYZE_SH" _ "$POD_PMS/$DBDIR" 2>/dev/null || true; } >"$csum"
  check "db.integrity_check(library blobs)" "ok ok" "$(kv library.integrity "$csum") $(kv blobs.integrity "$csum")"
  check db.table-list "$(grep '^count\.' "$dsum" | cut -d= -f1 | h16)" "$(grep '^count\.' "$csum" | cut -d= -f1 | h16)"
  bad=
  vol=
  n=0
  while IFS= read -r t; do
    case " $VOLATILE " in
      *" $t "*) vol="$vol $t=$(kv "count.$t" "$dsum")->$(kv "count.$t" "$csum")" ;;
      *)
        n=$((n + 1))
        if [ "$(kv "count.$t" "$dsum") $(kv "sha.$t" "$dsum")" != "$(kv "count.$t" "$csum") $(kv "sha.$t" "$csum")" ]; then bad="$bad $t"; fi
        ;;
    esac
  done < <(sed -n 's/^count\.\([^=]*\)=.*/\1/p' "$dsum")
  check "db.stable-tables-differing($n tables by count and row hash)" "" "${bad# }"
  echo "INFO tables the server rewrites by itself (rows dump->copy):$vol"
  for e in $VOLATILE_PARTS; do
    t=${e%%:*}
    k=${e#*:}
    kq=${k//,/$sep}
    v="select lower(substr(hex(sha3_query('select ' || (select group_concat('\"' || name || '\"', ', ') from pragma_table_info('$t') where name not in ('$kq')) || ' from \"$t\" order by id', 256)), 1, 16))"
    want=$(dumpdb_sql "$v" 2>/dev/null || true)
    [ -n "$want" ] || want=unreadable-in-the-dump
    check "db.$t-equals-the-dump-apart-from($k)" "$want" "$(px "$PSQL" "$POD_PMS/$DBDIR/$DB_LIBRARY" "$v" 2>/dev/null || true)"
  done

  echo "# carried files on the volume against the dump's hash list"
  while IFS= read -r f; do dirs+=("$f"); done < <(cut -f2 "$dir/chunks.txt")
  { px sh -c "$VOL_HASH_SH" _ "$POD_PMS" "${dirs[@]}" 2>/dev/null || true; } | LC_ALL=C sort >"$WORK/vol.sha"
  check "files.dumped-missing-or-different-outside-Cache($(grep -c -v '  Cache/' "$dir/files.sha") files)" 0 "$(LC_ALL=C comm -23 <(grep -v '  Cache/' "$dir/files.sha") "$WORK/vol.sha" | wc -l | tr -d ' ')"
  check files.account-cache-files-present "$(grep -c '  Cache/' "$dir/files.sha")" "$(grep -c '  Cache/' "$WORK/vol.sha")"
  echo "INFO account cache files the server rewrote: $(LC_ALL=C comm -23 <(grep '  Cache/' "$dir/files.sha") "$WORK/vol.sha" | wc -l | tr -d ' '); files the copy added in the carried directories: $(LC_ALL=C comm -13 "$dir/files.sha" "$WORK/vol.sha" | grep -c -v '  Cache/' || true)"

  echo "# authenticated API reads on the copy against the dumped database"
  gw_curl "$U/library/sections" >"$WORK/sections.json" 2>/dev/null || true
  check "api.sections(id:agent:scanner:folders)" "$(dumpdb_sql "select s.id || ':' || s.agent || ':' || s.scanner || ':' || (select group_concat(root_path, ',') from (select root_path from section_locations where library_section_id = s.id order by root_path)) from library_sections s order by s.id" | paste -sd' ' -)" \
    "$(jq -r '[.MediaContainer.Directory[] | {k: (.key | tonumber), s: "\(.key):\(.agent):\(.scanner):\([.Location[].path] | sort | join(","))"}] | sort_by(.k) | map(.s) | join(" ")' "$WORK/sections.json" 2>/dev/null || true)"
  check api.sections-refreshing false "$(jq -r '[.MediaContainer.Directory[].refreshing | tostring] | unique | join(" ")' "$WORK/sections.json" 2>/dev/null || true)"
  echo "INFO activities running on the copy: $(gw_json '.MediaContainer.size' "$U/activities")"
  want=$(dumpdb_sql "select library_section_id || ':' || metadata_type || '=' || count(*) from metadata_items where library_section_id in (select id from library_sections) group by library_section_id, metadata_type order by library_section_id, metadata_type" | paste -sd' ' -)
  got=
  for e in $want; do
    sec=${e%%:*}
    typ=${e#*:}
    typ=${typ%%=*}
    got="$got $sec:$typ=$(api_total "/library/sections/$sec/all?type=$typ&X-Plex-Container-Start=0&X-Plex-Container-Size=0")"
  done
  check "api.items(section:type=count)" "$want" "${got# }"
  # Watch state of the owner (account 1), as the unwatched filter reports it.
  want=$(dumpdb_sql "select mi.library_section_id || ':' || mi.metadata_type || '=' || sum(not exists (select 1 from metadata_item_settings s where s.guid = mi.guid and s.account_id = 1 and s.view_count > 0)) from metadata_items mi where mi.metadata_type in (1, 4, 10) and mi.library_section_id in (select id from library_sections) group by mi.library_section_id, mi.metadata_type order by mi.library_section_id, mi.metadata_type" | paste -sd' ' -)
  got=
  for e in $want; do
    sec=${e%%:*}
    typ=${e#*:}
    typ=${typ%%=*}
    got="$got $sec:$typ=$(api_total "/library/sections/$sec/all?type=$typ&unwatched=1&X-Plex-Container-Start=0&X-Plex-Container-Size=0")"
  done
  check "api.unwatched-by-the-owner(section:type=count)" "$want" "${got# }"
  check api.accounts "$(dumpdb_sql 'select count(*) from accounts')" "$(gw_json '.MediaContainer.size' "$U/accounts")"

  if [ -f "$dir/sample.txt" ] && [ -f "$dir/sample-source-hashes.txt" ] && [ -f "$dir/sample-dirtimes.txt" ]; then
    echo "# sample files (selected from the dump by \`sample\`): on the library mounts, and downloaded through the Gateway"
    while IFS= read -r f; do paths+=("$f"); done < <(cut -f4 "$dir/sample.txt")
    check "sample.files-on-the-mounts-equal-the-source(${#paths[@]} files)" "$(sha <"$dir/sample-source-hashes.txt")" "$({ px sha256sum -- "${paths[@]}" 2>/dev/null || true; } | LC_ALL=C sort | sha)"
    i=0
    # A detail request refreshes an item whose folders are newer than its last refresh (see
    # `sample`), which would change the copy: the per-file requests are made only when the
    # directories carry the source's times.
    if [ "$(sha <"$dir/sample-dirtimes.txt")" = "$({ kubectl exec -i -n "$NS" "deploy/$APP" -- sh -c "$DIRTIMES_SH" _ /data <"$dir/sample-dirtimes.txt" 2>/dev/null || true; } | sha)" ]; then got=yes; else got=no; fi
    check sample.directory-times-equal-the-source yes "$got"
    : >"$WORK/sample.run"
    if [ "$got" = yes ]; then cat "$dir/sample.txt" >"$WORK/sample.run"; else echo "INFO the per-file requests are skipped: they would make the server refresh the items (run \`sample\` again)"; fi
    while IFS=$'\t' read -r -u 3 part item bytes file; do
      i=$((i + 1))
      meta=$(gw_curl "$U/library/metadata/$item" 2>/dev/null || true)
      key=$(jq -r --argjson p "$part" '[.MediaContainer.Metadata[0].Media[]?.Part[]? | select(.id == $p)][0].key // ""' <<<"$meta" 2>/dev/null || true)
      check "sample.$i.api(part size, path-hash)" "$bytes $(printf '%s' "$file" | h16)" "$(jq -r --argjson p "$part" '[.MediaContainer.Metadata[0].Media[]?.Part[]? | select(.id == $p)][0].size // ""' <<<"$meta" 2>/dev/null || true) $(jq -j --argjson p "$part" '[.MediaContainer.Metadata[0].Media[]?.Part[]? | select(.id == $p)][0].file // ""' <<<"$meta" 2>/dev/null | h16)"
      # Without a part key the download check must fail on a path of its own, not on "/".
      [ -n "$key" ] || key=/library/parts/0/0/no-part-key-in-the-answer
      want=$(awk -v f="$file" 'substr($0, 67) == f { print substr($0, 1, 16) }' "$dir/sample-source-hashes.txt")
      check "sample.$i.download-through-the-gateway($((bytes / 1048576)) MiB, sha256)" "200 $want" "$(gw_code "$U$key" -r 0-0 | sed 's/206/200/') $({ GW_MAX_TIME=900 gw_curl "$U$key" 2>/dev/null || true; } | h16)"
      thumb=$(jq -r '.MediaContainer.Metadata[0] | (.thumb // .parentThumb // .grandparentThumb // "")' <<<"$meta" 2>/dev/null || true)
      if [ -n "$thumb" ]; then
        h=$({ gw_curl "$U$thumb" 2>/dev/null || true; } | sha)
        check "sample.$i.artwork(code, is a carried file)" "200 yes" "$(gw_code "$U$thumb") $(if grep -q "^$h  " "$dir/files.sha"; then echo yes; else echo no; fi)"
        if [ "$i" = 1 ]; then
          check "transcoder.image-resize(code type)" "200 image/jpeg" "$(gw_curl -o /dev/null -w '%{http_code} %{content_type}' "$U/photo/:/transcode?width=160&height=160&minSize=1&url=${thumb//\//%2F}" 2>/dev/null || true)"
        fi
      else
        echo "INFO sample $i: the item names no artwork"
      fi
    done 3<"$WORK/sample.run"
    rm -f "$WORK/sample.run"
    for t in metadata_items taggings; do
      check "sample.requests-left-$t-equal-to-the-dump" "$(kv "sha.library.$t" "$dsum")" "$(px "$PSQL" "$POD_PMS/$DBDIR/$DB_LIBRARY" "select lower(substr(hex(sha3_query('select * from \"$t\"', 256)), 1, 16))" 2>/dev/null || true)"
    done
  else
    echo "INFO no sample.txt, sample-source-hashes.txt and sample-dirtimes.txt in the dump directory: the file checks are skipped (run \`sample\`)"
  fi
  dumpdb_stop
  rm -f "$WORK/hdr"

  echo "# what the pod can reach (the image's own curl; 000 = no connection) and write"
  check net.to-the-internet-is-blocked 000 "$(pod_curl https://1.1.1.1/)"
  check net.to-plex.tv-is-blocked 000 "$(pod_curl https://plex.tv/)"
  check net.to-the-api-server-is-blocked 000 "$(pod_curl -k https://kubernetes.default.svc/version)"
  got=$({ kubectl exec -n "$NS" "deploy/$APP" -- getent hosts "$GW_HOST" 2>/dev/null </dev/null || true; } | awk '{ print $1; exit }')
  if [ -n "$got" ] && [ "$got" != "$GW_IP" ]; then
    check net.to-the-original-by-its-dns-address-is-blocked 000 "$(pod_curl -k --resolve "$GW_HOST:443:$got" "https://$GW_HOST/identity")"
  else
    echo "INFO $GW_HOST resolves to the Gateway or not at all from the pod: no original to stay away from"
  fi
  # shellcheck disable=SC2016  # expanded in the pod
  check "library-mounts(media music)" "read-only read-only" "$(px sh -c 'for d in /data/media /data/music; do if touch "$d/.plex-verify-write" 2>/dev/null; then rm -f "$d/.plex-verify-write"; printf "writable "; else printf "read-only "; fi; done' 2>/dev/null | sed 's/ $//')"
  check log.token-in-the-pod-log 0 "$(kubectl logs -n "$NS" "deploy/$APP" --tail=-1 2>/dev/null | grep -c -F -f "$WORK/tok" || true)"
  rm -f "$WORK/tok"
  echo "INFO working set (MiB, kubelet summary API): $(kubectl get --raw "/api/v1/nodes/$(kubectl get pod -n "$NS" -l "app.kubernetes.io/name=$APP" -o jsonpath='{.items[0].spec.nodeName}')/proxy/stats/summary" | jq -r --arg ns "$NS" '[.pods[] | select(.podRef.namespace == $ns) | "\(.podRef.name | sub("-[0-9a-f]{8,10}-[a-z0-9]{5}$"; "")): \(.memory.workingSetBytes / 1048576 | floor)"] | join(", ")')"
  echo "verify took $(($(now) - t0)) s"
  if [ "$FAILS" -gt 0 ]; then echo "RESULT: $FAILS check(s) FAILED"; exit 1; fi
  echo "RESULT: all checks passed"
}

case "${1:-}" in
  dump) source_dump cmd_dump "${2:-}" "exited:$APP" ;;
  restore) shift; cmd_restore "$@" ;;
  sample) shift; cmd_sample "$@" ;;
  verify) shift; source_verify cmd_verify "$@" ;;
  *) usage ;;
esac
