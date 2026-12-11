#!/usr/bin/env bash
# Nextcloud migration (core: app, PostgreSQL, Redis; Collabora Online, checked by verify).
# Dump from docker-host (read-only), restore into the cluster KUBECONFIG points at,
# copy the data directory (dev only), and verify the copy against the original.
#
#   MIGRATE_SOURCE_HOST=user@host nextcloud.sh dump <dir>
#   nextcloud.sh restore <dir>
#   MIGRATE_SOURCE_HOST=user@host nextcloud.sh sample <dir>   # DEV ONLY
#   MIGRATE_SOURCE_HOST=user@host nextcloud.sh verify <dir>
#
# VERIFY_WRITE=1 with verify adds a 1.25 GiB upload test (dev copy only).
#
# What each step does
#   dump     reads the original (read-only: sudo tar/find/sha256sum, docker exec pg_dump,
#            pg_dumpall --roles-only and SELECT-only psql with default_transaction_read_only=on,
#            one curl of status.php inside its container; no occ, no write, no temp file there).
#   restore  recreates the copy's database (the application's role first, with its original
#            verifier, then pg_restore, then the database-level grants pg_dump does not carry),
#            and rebuilds the html volume: the image's code (as the entrypoint's rsync does)
#            with the carried state (config/, custom_apps/, themes/, .htaccess) laid over it.
#   sample   DEV ONLY: copies the whole data directory into the dev volume (refuses elsewhere).
#   verify   compares the copy with the dump and with the original (see the checks it prints).
#
# How the three parts relate in time (the original keeps running)
#   1. database: one exported snapshot is held open on the source while pg_dump --snapshot and the
#      per-table row hashes run in it, so the dump and the table hashes are one instant.
#   2. html state: each carried tree is streamed, and accepted only when its (type, size, mtime,
#      path) list was identical before and after; the whole-tree hash list is taken just before
#      and after the stream too.
#   3. data directory: a manifest of SHA-256 per file, accepted only when the state list was
#      identical before and after. The three log files (nextcloud.log*, personal data, written
#      all the time) are left out and not copied.
#   The three are taken minutes apart, one after the other, not at one instant. That is acceptable
#   because this is a rehearsal against a copy: the file cache in the database may know a file the
#   data directory copy lacks or the reverse if the user changed something in between, and
#   verify reports that as a failure (run dump again) rather than hiding it. At cutover the
#   original is stopped first, so all three are taken from a quiet source.
# SOURCE_STOPPED=1: stop nextcloud, nextcloud-cron and nextcloud-office after
# draining editors; do not remove them. Keep nextcloud-postgres running for
# dump and verify. Redis is not read.
set -euo pipefail
umask 077

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
# shellcheck source-path=SCRIPTDIR
. "$HERE/lib.sh"

NS=nextcloud
KS=nextcloud
DEP=nextcloud
PG_POD=nextcloud-postgres-0
HELPER=nextcloud-restore
SAMPLE_NS=nextcloud-sample
# shellcheck disable=SC2034  # used by verify
FQDN=nextcloud.local.elmurphy.com
HTML_STATE_PATHS=(config custom_apps themes .htaccess)
SRC_HTML=/var/lib/docker/volumes/nextcloud-html/_data
SRC_DATA=/mnt/nextcloud/nextcloud-data
SRC_PG=nextcloud-postgres
DEV_DATA_HOSTPATH=/var/lib/dev-volumes/nextcloud-data

usage() { die "usage: $0 dump <dir> | restore <dir> | sample <dir> | verify <dir>"; }
h16() { shasum -a 256 | cut -c1-16; }
kv() { awk -F= -v k="$1" '$1 == k { print substr($0, length(k) + 2) }' "$2"; }
now() { date +%s; }
src_ssh_in() { ssh -o BatchMode=yes -o ConnectTimeout=8 "${MIGRATE_SOURCE_HOST:?set MIGRATE_SOURCE_HOST}" "$@"; }

# ---------------------------------------------------------------- SQL shared by both ends
# Per table: "<table>|<rows>|<md5 over the sorted md5 of every row's text>". The session
# settings pin every setting that changes how a value is rendered. It runs with the same
# server version on both sides (18.7); verify also runs it on a scratch restore of the dump
# in the copy's own server, so the dump is compared with a render from the same binary.
HASH_SQL=$(cat <<'SQL'
set timezone='UTC'; set datestyle='ISO, MDY'; set extra_float_digits=1; set bytea_output='hex'; set intervalstyle='postgres';
select format('select %L || ''|'' || count(*) || ''|'' || coalesce(md5(string_agg(h, '''' order by h)), ''-'') from (select md5(t::text) as h from %I.%I t) s', tablename, schemaname, tablename) from pg_tables where schemaname='public' order by tablename \gexec
SQL
)
# Facts about the server and the objects (the role name is never printed: only hashes and counts).
FACTS_SQL=$(cat <<'SQL'
select 'fact.server_version|'||current_setting('server_version');
select 'fact.data_checksums|'||current_setting('data_checksums');
select 'fact.database|'||pg_encoding_to_char(encoding)||'|'||datcollate||'|'||datctype||'|'||datlocprovider::text from pg_database where datname='nextcloud';
select 'fact.database_acl_md5|'||md5(pg_get_userbyid(datdba)||coalesce(datacl::text,'')) from pg_database where datname='nextcloud';
select 'fact.owners_acl_md5|'||md5(string_agg(c.relname||'|'||c.relkind::text||'|'||pg_get_userbyid(c.relowner)||'|'||coalesce(c.relacl::text,''), E'\n' order by c.relname, c.relkind)) from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public';
select 'fact.tables_owned_by_app_role|'||count(*) from pg_tables where schemaname='public' and tableowner=(select tableowner from pg_tables where tablename='oc_users');
select 'fact.tables_owned_by_other|'||count(*) from pg_tables where schemaname='public' and tableowner<>(select tableowner from pg_tables where tablename='oc_users');
select 'fact.sequences_owned_by_app_role|'||count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relkind='S' and c.relowner=(select relowner from pg_class where relname='oc_users');
select 'fact.app_role_len|'||length(tableowner) from pg_tables where tablename='oc_users';
select 'fact.app_role_sha|'||left(md5(tableowner),8) from pg_tables where tablename='oc_users';
select 'fact.app_role_attrs|'||rolsuper||'|'||rolcreatedb||'|'||rolcreaterole||'|'||rolcanlogin||'|'||rolreplication from pg_roles where oid=(select relowner from pg_class where relname='oc_users');
select 'fact.app_role_verifier_md5|'||md5(rolpassword) from pg_authid where oid=(select relowner from pg_class where relname='oc_users');
select 'fact.app_role_verifier_kind|'||left(rolpassword, 13) from pg_authid where oid=(select relowner from pg_class where relname='oc_users');
select 'fact.role_count|'||count(*) from pg_roles where rolname !~ '^pg_';
select 'fact.extensions|'||string_agg(extname, ',' order by extname) from pg_extension;
select 'fact.large_objects|'||count(*) from pg_largeobject_metadata;
SQL
)

status_fields() {
  jq -r '"installed=\(.installed) maintenance=\(.maintenance) needsDbUpgrade=\(.needsDbUpgrade) version=\(.version)"' 2>/dev/null || echo unreadable
}

# tar_list <tar> <list-out> <state> <required-root>...: read a validated tar as a stream
# (nothing is extracted: the laptop's
# filesystem is case-insensitive). Writes "sha256  path" for every regular file, sorted
# bytewise, to <list-out>; prints "files dirs bytes".
tar_list() {
  python3 -I -c '
import hashlib, os, sys, tarfile
tf = tarfile.open(sys.argv[1], mode="r|", encoding="utf-8", errors="surrogateescape")
shas, files, dirs, total = [], 0, 0, 0
members = []
required = set(map(os.fsencode, sys.argv[4:]))
for m in tf:
    required.discard(m.name.encode("utf-8", "surrogateescape").rstrip(b"/"))
    if m.isdir() and m.name in (".", "./"):
        continue
    if len(sys.argv) > 3:
        p = m.name.encode("utf-8", "surrogateescape")
        kind = b"d" if m.isdir() else b"l" if m.issym() else b"f" if m.isreg() or m.islnk() else None
        if kind is not None:
            # GNU tar long-name records can retain a directory separator.
            members.append((kind, str(m.size).encode() if m.isreg() else b"0", p.rstrip(b"/") if m.isdir() else p))
    if m.isdir():
        if m.name not in (".", "./"):
            dirs += 1
        continue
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
    files += 1
    total += m.size
if required:
    sys.exit("tar is missing a required root")
if len(sys.argv) > 3:
    with open(sys.argv[3], "rb") as state:
        expected = []
        for line in state:
            kind, size, _, path = line.rstrip(b"\n").split(b" ", 3)
            expected.append((kind, size if kind == b"f" else b"0", path))
    # A tar hardlink carries a name but no bytes of its own.
    sizes = {path: size for kind, size, path in expected if kind == b"f"}
    for m in tf.getmembers():
        if m.islnk():
            path = m.name.encode("utf-8", "surrogateescape")
            members.remove((b"f", b"0", path))
            members.append((b"f", sizes.get(m.linkname.encode("utf-8", "surrogateescape"), b"-"), path))
    if sorted(expected) != sorted(members):
        sys.exit("tar does not match the source member list")
shas.sort()
with open(sys.argv[2], "wb") as out:
    out.write(b"".join(l + b"\n" for l in shas))
print(files, dirs, total)
' "$@"
}

# ---------------------------------------------------------------- source reads (read-only)
# src_treestate <root> <path>...: "<type> <size> <mtime> <path>" of every file, link and directory.
# shellcheck disable=SC2016  # expanded by the remote shell
src_treestate() {
  src_run sudo -n bash -o pipefail -c 'cd "$1" && shift && find "$@" \( -type f -o -type l -o -type d \) -printf "%y %s %Ts %p\n" | LC_ALL=C sort | gzip -1' _ "$@" 2>/dev/null | gzip -dc
}
# The data directory without the three log files (see the header).
# shellcheck disable=SC2016
src_datastate() {
  src_run sudo -n bash -o pipefail -c 'cd "$1" && find . -mindepth 1 \( -path ./nextcloud.log -o -path "./nextcloud.log.*" \) -prune -o \( -type f -o -type d \) -printf "%y %s %Ts %p\n" | LC_ALL=C sort | gzip -1' _ "$SRC_DATA" 2>/dev/null | gzip -dc
}
src_datatar() { src_run sudo -n tar -C "$SRC_DATA" --exclude=./nextcloud.log --exclude='./nextcloud.log.*' -cf - .; }
# The whole html tree but data/ and the lock: content hashes, then modes and owners.
# shellcheck disable=SC2016
src_htmlhashes() {
  src_run sudo -n bash -o pipefail -c 'cd "$1" && find . -path ./data -prune -o -path ./nextcloud-init-sync.lock -prune -o \( -type f -o -type l \) -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum | gzip -1' _ "$SRC_HTML" 2>/dev/null | gzip -dc
}
# shellcheck disable=SC2016
src_htmlmodes() {
  src_run sudo -n bash -o pipefail -c 'cd "$1" && find . -path ./data -prune -o -path ./nextcloud-init-sync.lock -prune -o -printf "%p %y %m %U:%G\n" | LC_ALL=C sort | gzip -1' _ "$SRC_HTML" 2>/dev/null | gzip -dc
}

# The whole HTML observation is one attempt: a retry restarts at the first hash list.
html_state() { # <out.tar>
  local out=$1 n dir bad
  dir=${out%/*}
  for n in 1 2 3 4; do
    if src_htmlhashes >"$WORK/html-tree.sha" && [ -s "$WORK/html-tree.sha" ] &&
      src_htmlmodes >"$WORK/html-modes.txt" && [ -s "$WORK/html-modes.txt" ] &&
      src_treestate "$SRC_HTML" "${HTML_STATE_PATHS[@]}" >"$WORK/html.before" && [ -s "$WORK/html.before" ] &&
      SOURCE_STOPPED=1 src_capture "$out" sudo -n tar -C "$SRC_HTML" -cf - "${HTML_STATE_PATHS[@]}" &&
      tar_complete "$out" &&
      src_treestate "$SRC_HTML" "${HTML_STATE_PATHS[@]}" >"$WORK/html.after" && cmp -s "$WORK/html.before" "$WORK/html.after" &&
      tar_list "$out" "$WORK/html-state.sha.part" "$WORK/html.before" "${HTML_STATE_PATHS[@]}" >"$WORK/hs.out" 2>/dev/null &&
      src_htmlhashes >"$WORK/html-tree.after" && cmp -s "$WORK/html-tree.sha" "$WORK/html-tree.after"; then
      # Every file in the state tar must equal the tree hash list's entry for that path.
      bad=$(awk 'FILENAME == ARGV[1] { a[substr($0, 67)] = substr($0, 1, 64); next } { p = "./" substr($0, 67); if (!(p in a) || a[p] != substr($0, 1, 64)) bad++ } END { print bad + 0 }' "$WORK/html-tree.sha" "$WORK/html-state.sha.part") || break
      if [ "$bad" = 0 ]; then
        HTML_STATE_HASH=$(shasum -a 256 <"$WORK/html.before" | cut -c1-64) || break
        mv "$WORK/html-state.sha.part" "$dir/html-state.sha" || break
        HTML_ATTEMPTS=$n
        return 0
      fi
    fi
    log "html state: failed to read a consistent archive (attempt $n)"
    [ "$SOURCE_STOPPED" = 0 ] || break
  done
  rm -f "$out" "$WORK/html-state.sha.part"
  return 1
}

# data_manifest <dir>: stage the tar to check its EOF and member list, then discard it.
# Only the hash list is kept, and only when the state list was identical before and after.
data_manifest() {
  local dir=$1 n out expected
  for n in 1 2 3 4; do
    if src_datastate >"$WORK/data.before" &&
      src_datatar >"$WORK/data.tar" 2>/dev/null && tar_complete "$WORK/data.tar" &&
      out=$(tar_list "$WORK/data.tar" "$dir/data-manifest.sha.part" "$WORK/data.before" . 2>/dev/null) &&
      src_datastate >"$WORK/data.after" && cmp -s "$WORK/data.before" "$WORK/data.after"; then
      expected=$(awk '$1 == "f" { f++; s += $2 } $1 == "d" { d++ } END { print f + 0, d + 0, s + 0 }' "$WORK/data.before") || break
      if [ "$expected" = "$out" ]; then
        DATA_STATE_HASH=$(shasum -a 256 <"$WORK/data.before" | cut -c1-16) || break
        read -r DATA_FILES DATA_DIRS DATA_BYTES <<<"$out" || break
        rm -f "$WORK/data.tar" || break
        mv "$dir/data-manifest.sha.part" "$dir/data-manifest.sha" || break
        DATA_ATTEMPTS=$n
        return 0
      fi
    fi
    log "data: failed to read a consistent manifest (attempt $n)"
    [ "$SOURCE_STOPPED" = 0 ] || break
  done
  rm -f "$dir/data-manifest.sha.part" "$WORK/data.tar"
  return 1
}

# ---------------------------------------------------------------- dump
# Each attempt owns its snapshot connection. A failed consumer discards the snapshot
# before another attempt starts; never retry pg_dump against a previous snapshot.
dump_snapshot() (
  local dir=$1 n snap role SNAP_PID=
  trap 'exec 8>&-; if [ -n "$SNAP_PID" ]; then kill "$SNAP_PID" 2>/dev/null || true; wait "$SNAP_PID" 2>/dev/null || true; fi' EXIT
  log "database: exporting a snapshot (read-only transaction held open over SSH)"
  rm -f "$WORK/in" "$WORK/out" "$WORK/err" || return 1
  mkfifo "$WORK/in" || return 1
  src_ssh_in "docker exec -i -e 'PGOPTIONS=-c default_transaction_read_only=on' $SRC_PG psql -U nextcloud -d nextcloud -At -q -v ON_ERROR_STOP=1" <"$WORK/in" >"$WORK/out" 2>"$WORK/err" &
  SNAP_PID=$!
  exec 8>"$WORK/in" || return 1
  echo "begin isolation level repeatable read read only;" >&8 || return 1
  echo "select pg_export_snapshot();" >&8 || return 1
  for n in $(seq 1 30); do
    if [ -f "$WORK/out" ] && IFS= read -r snap <"$WORK/out"; then break; fi
    kill -0 "$SNAP_PID" 2>/dev/null || break
    sleep 1
  done
  IFS= read -r snap <"$WORK/out" || return 1
  [[ "$snap" =~ ^[0-9A-Fa-f]+-[0-9A-Fa-f]+-[0-9]+$ ]] || return 1
  log "pg_dump --snapshot (custom format, streamed)"
  # The gzip trailer detects a short SSH stream even when SSH reports success.
  # shellcheck disable=SC2016 # expanded in the database container
  src_run docker exec -e 'PGOPTIONS=-c default_transaction_read_only=on' "$SRC_PG" bash -o pipefail -c 'pg_dump "$@" | gzip -1' _ -U nextcloud -Fc --snapshot="$snap" nextcloud 2>/dev/null |
    gzip -dc >"$WORK/nextcloud.dump" || return 1
  [ -s "$WORK/nextcloud.dump" ] || return 1
  log "per-table counts and row hashes, and facts, in the same snapshot"
  { echo "$HASH_SQL"; echo "$FACTS_SQL"; echo "select 'fact.role_name|'||tableowner from pg_tables where tablename='oc_users';"; echo "select 'END';"; } >&8 || return 1
  for n in $(seq 1 300); do grep -q '^END$' "$WORK/out" && break; kill -0 "$SNAP_PID" 2>/dev/null || break; sleep 1; done
  grep -q '^END$' "$WORK/out" || return 1
  exec 8>&- || return 1
  if wait "$SNAP_PID"; then SNAP_PID=; else SNAP_PID=; return 1; fi
  # Table lines are "<table>|<rows>|<md5>"; every other line starts with "fact.".
  grep -E '^[a-z_0-9]+\|[0-9]+\|' "$WORK/out" | LC_ALL=C sort >"$dir/table-hashes.txt" || return 1
  grep -E '^fact\.' "$WORK/out" | grep -v '^fact\.role_name|' >"$dir/db-facts.txt" || return 1
  role=$(awk -F'|' '$1 == "fact.role_name" { print $2 }' "$WORK/out") || return 1
  [ -n "$role" ] || return 1
  log "database: $(wc -l <"$dir/table-hashes.txt" | tr -d ' ') tables hashed; facts:"
  cat "$dir/db-facts.txt"

  # ---- roles: only the application's role (its name is personal data and is never printed)
  log "roles: pg_dumpall --roles-only, filtered to the application's role (the superuser nextcloud is created by the Secret, not carried)"
  # Role selection depends on this snapshot; do not retry the role stream on its own.
  # shellcheck disable=SC2016  # expanded by the source host shell
  SOURCE_STOPPED=1 src_framed sh -c 'docker exec "$@" && printf "\n%s\n" .complete' _ \
    -e 'PGOPTIONS=-c default_transaction_read_only=on' "$SRC_PG" pg_dumpall -U nextcloud --roles-only \
    >"$WORK/roles.raw" || return 1
  ROLE=$role awk '
    { n = $3; sub(/;.*/, "", n); gsub(/"/, "", n) }
    ($1 == "CREATE" || $1 == "ALTER") && $2 == "ROLE" { if (n == ENVIRON["ROLE"]) print; else other++ }
    END { print "# other role statements left out: " other + 0 > "/dev/stderr" }' <"$WORK/roles.raw" >"$WORK/roles.sql" || return 1
  if [ "$(grep -c '^CREATE ROLE .*;$' "$WORK/roles.sql")" != 1 ] ||
    [ "$(grep -c '^ALTER ROLE .*;$' "$WORK/roles.sql")" != 1 ]; then
    return 1
  fi
  printf '%s\n' "${#role}" >"$WORK/role.len" || return 1
  mv "$WORK/roles.sql" "$WORK/nextcloud.dump" "$dir/" || return 1
)

cmd_dump() {
  local dest=${1:-} dir t0 n tries artifact
  [ -n "$dest" ] || usage
  need ssh python3 jq shasum gzip
  mkdir -p "$dest"
  chmod 700 "$dest"
  t0=$(now)
  WORK=$(mktemp -d)
  trap 'rm -rf -- "$WORK"' EXIT
  dir=$WORK/dump
  mkdir "$dir"
  local rec="$dir/record.txt"
  # Invalidate an earlier record, then stage all new artifacts until the reads succeed.
  rm -f -- "$dest/record.txt"

  if [ "$SOURCE_STOPPED" = 1 ]; then
    local version version_string image
    # Read the literal version from the installed tree without executing PHP.
    # The release tarball uses array(...); the source tag uses [...].
    # shellcheck disable=SC2016 # sed matches a literal PHP variable name
    version=$(src_framed sh -c 'sudo -n cat "$1" && printf "\n%s\n" .complete' _ "$SRC_HTML/version.php" | sed -nE \
      -e 's/^(\$OC_Version[[:space:]]*=[[:space:]]*)array\(([^()]*)\);$/\1[\2];/' \
      -e 's/^\$OC_Version[[:space:]]*=[[:space:]]*\[([0-9]+),[[:space:]]*([0-9]+),[[:space:]]*([0-9]+),[[:space:]]*([0-9]+)\];$/\1.\2.\3.\4/p') || die 'could not read the installed Nextcloud version'
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'no version in the installed Nextcloud tree'
    # shellcheck disable=SC2016  # expanded by the source host shell
    image=$(src_framed sh -c 'docker inspect --format "$1" "$2" && printf "%s\n" .complete' _ '{{.Config.Image}}' nextcloud) || die 'could not read the source image'
    version_string=$(source_image_tag "$image")
    [ -n "${version_string%-apache}" ] || die 'no version in the source image'
    printf '%s\n' "${version_string%-apache}" >"$dir/version-string-source.txt"
    printf 'installed=true maintenance=false needsDbUpgrade=false version=%s\n' "$version" >"$dir/status-source.txt"
  else
    log "status.php of the original (curl inside its container)"
    local status
    # shellcheck disable=SC2016  # expanded by the source host shell
    status=$(src_framed sh -c 'docker exec "$@" && printf "\n%s\n" .complete' _ \
      nextcloud curl -fsS http://localhost/status.php | status_fields) || die 'could not read source status.php'
    [[ "$status" =~ ^installed=(true|false)\ maintenance=(true|false)\ needsDbUpgrade=(true|false)\ version=[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'invalid source status.php'
    printf '%s\n' "$status" >"$dir/status-source.txt"
  fi
  cat "$dir/status-source.txt"

  tries=$(src_tries)
  for ((n = 1; n <= tries; n++)); do
    if dump_snapshot "$dir"; then break; fi
    [ "$n" -lt "$tries" ] || die 'could not read a coherent source database snapshot'
    log "database: retrying with a fresh snapshot (attempt $((n + 1)))"
    sleep 2
  done

  # ---- html state
  log "html volume: whole-tree hash list (minus data/ and the lock), then the state tar (${HTML_STATE_PATHS[*]})"
  html_state "$WORK/html-state.tar" || die "could not read a consistent html state archive"
  mv "$WORK"/html-*.sha "$WORK/html-modes.txt" "$WORK/html-state.tar" "$dir/"
  chmod 600 "$dir"/html-*.sha "$dir"/html-modes.txt "$dir/html-state.tar"
  log "html: $(wc -l <"$dir/html-tree.sha" | tr -d ' ') files and links in the tree list; state tar $(cut -d' ' -f1 "$WORK/hs.out") files (after $HTML_ATTEMPTS attempt(s), state hash $(cut -c1-16 <<<"$HTML_STATE_HASH"))"

  # ---- data directory manifest
  log "data directory: manifest of every file by SHA-256 (only the list kept; the three log files are left out)"
  data_manifest "$dir" || die "the data directory kept changing"
  chmod 600 "$dir/data-manifest.sha"
  local logs
  # shellcheck disable=SC2016  # expanded by the remote shell
  logs=$(src_framed sudo -n bash -o pipefail -c 'cd "$1" && for f in nextcloud.log nextcloud.log.*; do
    if [ -f "$f" ]; then stat -c %s "$f" || exit; fi
  done | awk "{ n++; s += \$1 } END { print n + 0, s + 0 }" && printf "%s\n" .complete' _ "$SRC_DATA") || die 'could not read the excluded log counts'
  [[ "$logs" =~ ^[0-9]+\ [0-9]+$ ]] || die 'invalid excluded log counts'
  log "data: $DATA_FILES files, $DATA_DIRS directories, $DATA_BYTES bytes (after $DATA_ATTEMPTS attempt(s), state $DATA_STATE_HASH); log files left out (count bytes): $logs"

  {
    echo "dumped_at=$(date -u +%FT%TZ)"
    echo "role_len=$(cat "$WORK/role.len")"
    echo "dump.sha256=$(shasum -a 256 <"$dir/nextcloud.dump" | cut -c1-64)"
    echo "roles.sha256=$(shasum -a 256 <"$dir/roles.sql" | cut -c1-64)"
    echo "html-state.sha256=$(shasum -a 256 <"$dir/html-state.tar" | cut -c1-64)"
    echo "html-tree.sha256=$(shasum -a 256 <"$dir/html-tree.sha" | cut -c1-64)"
    echo "data-manifest.sha256=$(shasum -a 256 <"$dir/data-manifest.sha" | cut -c1-64)"
    echo "data.files=$DATA_FILES"
    echo "data.dirs=$DATA_DIRS"
    echo "data.bytes=$DATA_BYTES"
    echo "data.logs=$logs"
  } >"$rec"
  for artifact in "$dir"/*; do
    [ "$artifact" = "$rec" ] || mv -f -- "$artifact" "$dest/"
  done
  mv -f -- "$rec" "$dest/"
  log "dump finished in $(($(now) - t0)) s"
}

# ---------------------------------------------------------------- restore
RESTORE_REPLICAS=1
RESTORE_WORK=
restore_state() {
  trap - EXIT
  set +e
  log "removing the helper pod, resuming Flux and scaling $DEP to $RESTORE_REPLICAS"
  kubectl delete pod "$HELPER" -n "$NS" --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1
  [ -z "$RESTORE_WORK" ] || rm -rf "$RESTORE_WORK"
  flux_resume "$KS"
  kubectl scale "deploy/$DEP" -n "$NS" --replicas="$RESTORE_REPLICAS" >/dev/null
  timeout 650 kubectl rollout status "deploy/$DEP" -n "$NS" --timeout=600s >&2
}

# stop_app: suspend Flux (through flux_suspend: a plain patch does not hold) and scale to 0.
stop_app() {
  RESTORE_REPLICAS=$(kubectl get "deploy/$DEP" -n "$NS" -o jsonpath='{.spec.replicas}')
  [ "${RESTORE_REPLICAS:-0}" -ge 1 ] || RESTORE_REPLICAS=1
  flux_suspend "$KS"
  kubectl scale "deploy/$DEP" -n "$NS" --replicas=0 >/dev/null
  timeout 200 kubectl wait --for=delete pod -l app.kubernetes.io/name=nextcloud -n "$NS" --timeout=180s >/dev/null
}

# pg_admin <db>: psql as the superuser inside the copy's Postgres; SQL on stdin.
pg_admin() { kubectl exec -i -n "$NS" "$PG_POD" -- psql -U nextcloud -d "${1:-postgres}" -At -q -v ON_ERROR_STOP=1; }

# facts_compare <dir>: the same facts as at dump time, taken from the copy.
facts_compare() {
  local dir=$1 line k want got
  kubectl exec -i -n "$NS" "$PG_POD" -- env 'PGOPTIONS=-c default_transaction_read_only=on' psql -U nextcloud -d nextcloud -At -q <<<"$FACTS_SQL" >"$WORK/facts-copy.txt"
  while IFS= read -r line; do
    k=${line%%|*}
    want=${line#*|}
    got=$(awk -F'|' -v k="$k" '$1 == k { print substr($0, length(k) + 2) }' "$WORK/facts-copy.txt")
    if [ "$k" = fact.server_version ]; then want=${want%% *}; got=${got%% *}; fi
    check "$k" "$want" "$got"
  done <"$dir/db-facts.txt"
}

# A pod with the app's image and user on the html volume only (no credentials, no network need).
start_helper() {
  local image
  image=$(kubectl get "deploy/$DEP" -n "$NS" -o jsonpath='{.spec.template.spec.containers[?(@.name=="nextcloud")].image}')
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
    runAsUser: 33
    runAsGroup: 33
    fsGroup: 33
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: tools
      image: $image
      command: [sleep, "7200"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: [ALL]
      resources:
        requests:
          cpu: 50m
          memory: 64Mi
        limits:
          memory: 512Mi
      volumeMounts:
        - {name: html, mountPath: /var/www/html}
  volumes:
    - name: html
      persistentVolumeClaim:
        claimName: html
EOF
  kubectl wait --for=condition=Ready "pod/$HELPER" -n "$NS" --timeout=240s >/dev/null
}

pod_htmlhashes() {
  # shellcheck disable=SC2016  # expanded by the container's shell
  kubectl exec -n "$NS" "$HELPER" -- sh -c 'cd /var/www/html && find . -path ./data -prune -o -path ./nextcloud-init-sync.lock -prune -o \( -type f -o -type l \) -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum 2>/dev/null'
}

cmd_restore() {
  local dir=${1:-} t0 t1 role f want got
  for f in nextcloud.dump roles.sql html-state.tar html-tree.sha html-modes.txt db-facts.txt table-hashes.txt record.txt; do
    [ -f "$dir/$f" ] || die "no complete dump in $dir ($f is missing; run dump first)"
  done
  need kubectl shasum awk
  refuse_cutover_egress "$NS" restore
  FAILS=0
  RESTORE_WORK=$(mktemp -d)
  WORK=$RESTORE_WORK
  t0=$(now)
  trap restore_state EXIT
  check dump-sha256-equals-record "$(kv dump.sha256 "$dir/record.txt")" "$(shasum -a 256 <"$dir/nextcloud.dump" | cut -c1-64)"
  check html-state-sha256-equals-record "$(kv html-state.sha256 "$dir/record.txt")" "$(shasum -a 256 <"$dir/html-state.tar" | cut -c1-64)"
  [ "$FAILS" = 0 ] || die "the dump files do not match their record"
  log "suspending Flux Kustomization $KS and stopping $DEP"
  stop_app
  role=$(awk '$1 == "CREATE" && $2 == "ROLE" { n = $3; sub(/;.*/, "", n); gsub(/"/, "", n); print n }' "$dir/roles.sql")
  [ -n "$role" ] || die "no role in roles.sql"

  log "database: recreating (the application's role first, with its original verifier; the superuser comes from the Secret)"
  kubectl wait --for=condition=Ready "pod/$PG_POD" -n "$NS" --timeout=180s >/dev/null
  t1=$(now)
  # Errors and notices can name the role: nothing from these two commands is printed.
  printf 'drop database if exists nextcloud with (force);\ndrop role if exists "%s";\ncreate database nextcloud owner nextcloud;\n' "$role" | pg_admin postgres >/dev/null 2>&1 || die "could not recreate the database"
  pg_admin postgres <"$dir/roles.sql" >/dev/null 2>&1 || die "could not create the application's role"
  # pg_dump -Fc does not carry database-level grants. The source revoked PUBLIC and granted CONNECT
  # to the application's role only (datacl {owner=CTc/owner,role=c/owner}); do the same.
  printf 'revoke all on database nextcloud from public;\ngrant connect on database nextcloud to "%s";\n' "$role" | pg_admin postgres >/dev/null 2>&1 || die "could not set the database grants"
  if ! kubectl exec -i -n "$NS" "$PG_POD" -- pg_restore -U nextcloud -d nextcloud --exit-on-error --single-transaction <"$dir/nextcloud.dump" >"$WORK/pgr.out" 2>"$WORK/pgr.err"; then
    log "pg_restore failed; first line of its error with the role name replaced:"
    head -1 "$WORK/pgr.err" | sed "s/$role/oc-role/g" | cut -c1-160 >&2 || true
    die "pg_restore failed"
  fi
  echo 'analyze;' | pg_admin nextcloud >/dev/null
  log "database restored in $(($(now) - t1)) s (pg_restore stderr: $(wc -c <"$WORK/pgr.err" | tr -d ' ') bytes)"
  facts_compare "$dir"
  check tables-in-public "$(wc -l <"$dir/table-hashes.txt" | tr -d ' ')" "$(echo "select count(*) from pg_tables where schemaname='public'" | pg_admin nextcloud)"

  log "html volume: empty it, copy the image's code (what the entrypoint does), lay the carried state over it"
  t1=$(now)
  start_helper
  kubectl exec -n "$NS" "$HELPER" -- find /var/www/html -mindepth 1 -delete
  kubectl exec -n "$NS" "$HELPER" -- rsync -rlDp --exclude-from=/upgrade.exclude /usr/src/nextcloud/ /var/www/html/
  kubectl exec -n "$NS" "$HELPER" -- rsync -rlDp --include /version.php --exclude '/*' /usr/src/nextcloud/ /var/www/html/
  kubectl exec -i -n "$NS" "$HELPER" -- tar -C /var/www/html -p --no-same-owner -xf - <"$dir/html-state.tar"
  log "html volume populated in $(($(now) - t1)) s; comparing the whole tree (data/ and the lock left out) with the source's hash list"
  pod_htmlhashes >"$WORK/vol-tree.sha"
  check html-tree-equals-source "$(shasum -a 256 <"$dir/html-tree.sha" | cut -c1-64)" "$(shasum -a 256 <"$WORK/vol-tree.sha" | cut -c1-64)"
  if ! cmp -s "$dir/html-tree.sha" "$WORK/vol-tree.sha"; then
    echo "differing path classes (first two components, count):"
    diff "$dir/html-tree.sha" "$WORK/vol-tree.sha" | awk '/^[<>]/ { split(substr($0, 69), a, "/"); print $1, a[2] "/" a[3] }' | sort | uniq -c | sort -rn | head -12 || true
  fi
  # shellcheck disable=SC2016
  kubectl exec -n "$NS" "$HELPER" -- sh -c 'cd /var/www/html && find . -path ./data -prune -o -path ./nextcloud-init-sync.lock -prune -o -printf "%p %y %m %U:%G\n" | LC_ALL=C sort' >"$WORK/vol-modes.txt"
  grep -v '^\. d ' "$dir/html-modes.txt" >"$WORK/src-modes.txt" || true
  grep -v '^\. d ' "$WORK/vol-modes.txt" >"$WORK/vol-modes2.txt" || true
  got=$(diff "$WORK/src-modes.txt" "$WORK/vol-modes2.txt" | grep -c '^>' || true)
  echo "INFO modes or owners on the volume that differ from the source: $got of $(wc -l <"$WORK/src-modes.txt" | tr -d ' ') entries (the top directory is left out)"
  if [ "$got" != 0 ]; then diff "$WORK/src-modes.txt" "$WORK/vol-modes2.txt" | awk '/^>/ { print $(NF-2), $(NF-1), $NF }' | sort | uniq -c | sort -rn | head -5 || true; fi
  if [ "$FAILS" -gt 0 ]; then die "restore: $FAILS check(s) FAILED"; fi
  log "restore finished in $(($(now) - t0)) s; $DEP starts when the trap scales it back up"
}

# ---------------------------------------------------------------- sample (dev only)
SAMPLE_CLEAN=0
sample_cleanup() {
  trap - EXIT
  set +e
  if [ "$SAMPLE_CLEAN" = 1 ]; then
    timeout 180 kubectl delete namespace "$SAMPLE_NS" --ignore-not-found --wait=true >/dev/null 2>&1
  fi
  restore_state
}

# DEV ONLY: copy the whole data directory (the three log files left out) into the dev volume.
cmd_sample() {
  local dir=${1:-} image t0 got n
  [ -f "$dir/data-manifest.sha" ] || die "no $dir/data-manifest.sha (run dump first)"
  need kubectl ssh shasum
  kubectl get secret dev-ca -n cert-manager >/dev/null 2>&1 || die "refusing to run: this is not the dev cluster (no dev-ca secret)"
  FAILS=0
  RESTORE_WORK=$(mktemp -d)
  WORK=$RESTORE_WORK
  t0=$(now)
  image=$(kubectl get "deploy/$DEP" -n "$NS" -o jsonpath='{.spec.template.spec.containers[?(@.name=="nextcloud")].image}')
  trap sample_cleanup EXIT
  log "suspending Flux Kustomization $KS and stopping $DEP while the files are copied"
  stop_app
  SAMPLE_CLEAN=1
  timeout 180 kubectl delete namespace "$SAMPLE_NS" --ignore-not-found --wait=true >/dev/null
  # A short-lived privileged namespace: the dev volume is a root-owned hostPath.
  kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $SAMPLE_NS
  labels:
    pod-security.kubernetes.io/enforce: privileged
EOF
  for n in $(seq 1 30); do kubectl get sa default -n "$SAMPLE_NS" >/dev/null 2>&1 && break; sleep 1; done
  kubectl apply -f - >/dev/null <<EOF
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
      command: [sleep, "7200"]
      volumeMounts:
        - {name: data, mountPath: /dest}
  volumes:
    - name: data
      hostPath:
        path: $DEV_DATA_HOSTPATH
        type: DirectoryOrCreate
EOF
  kubectl wait --for=condition=Ready pod/sample -n "$SAMPLE_NS" --timeout=240s >/dev/null
  kubectl exec -n "$SAMPLE_NS" sample -- find /dest -mindepth 1 -delete
  log "copying the data directory (read-only sudo tar on the source, streamed to the pod)"
  src_datatar | kubectl exec -i -n "$SAMPLE_NS" sample -- tar -C /dest -p --no-same-owner -xf -
  # Nextcloud refuses a data directory whose mode does not end in 0 (OC_Util::checkDataDirectoryPermissions
  # tries chmod 0770 itself), and the app runs as 33:33.
  kubectl exec -n "$SAMPLE_NS" sample -- chown -R 33:33 /dest
  # shellcheck disable=SC2016
  kubectl exec -n "$SAMPLE_NS" sample -- sh -c 'cd /dest && find . -type f -print0 | xargs -0 -r sha256sum | LC_ALL=C sort' >"$WORK/vol-data.sha"
  check data-hash-list-equals-dump "$(shasum -a 256 <"$dir/data-manifest.sha" | cut -c1-64)" "$(shasum -a 256 <"$WORK/vol-data.sha" | cut -c1-64)"
  check data-file-count "$(kv data.files "$dir/record.txt")" "$(wc -l <"$WORK/vol-data.sha" | tr -d ' ')"
  # shellcheck disable=SC2016
  got=$(kubectl exec -n "$SAMPLE_NS" sample -- sh -c 'find /dest \( ! -user 33 -o ! -group 33 \) | wc -l; stat -c %a /dest' | tr '\n' ' ')
  check owner-33-and-top-mode "0 770 " "$got"
  if [ "$FAILS" -gt 0 ]; then
    echo "(a mismatch can mean the original changed a file after the dump: run dump again)"
    die "sample: $FAILS check(s) FAILED"
  fi
  log "sample finished in $(($(now) - t0)) s"
}

# ---------------------------------------------------------------- verify
# Tables the copy changes by itself after a start with no cron (measured, see the header):
# the audit trail of its own app-password creation. Everything else must equal the dump.
SELF_CHANGING="oc_activity oc_activity_mq oc_notifications"
SCRATCH_DB=nc_scratch
TOKEN_MADE=0

# app_sh: run a script given on stdin in the app pod (nothing but the script's output comes back).
app_sh() { kubectl exec -i -n "$NS" "deploy/$DEP" -c nextcloud -- sh -s; }

# remove_token: delete every app password named $TOKEN_NAME; prints the user's token count.
remove_token() {
  app_sh <<'EOF'
cd /var/www/html
uid=$(php occ user:list --output=json | php -r '$a=json_decode(stream_get_contents(STDIN),true); echo array_key_first($a);')
for id in $(php occ user:auth-tokens:list "$uid" --output=json | php -r '$a=json_decode(stream_get_contents(STDIN),true); foreach($a as $t) if($t["name"]==="verify-temporary") echo $t["id"],"\n";'); do
  php occ user:auth-tokens:delete "$uid" "$id" --no-warnings >/dev/null 2>&1
done
php occ user:auth-tokens:list "$uid" --output=json | php -r '$a=json_decode(stream_get_contents(STDIN),true); echo count($a),"\n";'
EOF
}

verify_cleanup() {
  trap - EXIT
  set +e
  if [ "$TOKEN_MADE" = 1 ]; then
    log "removing the temporary app password"
    remove_token >/dev/null 2>&1
  fi
  [ ! -s "$WORK/etags.before" ] || office_etag_restore >/dev/null 2>&1
  if [ -n "$OFFICE_WOPI_MAX" ]; then
    echo "delete from oc_richdocuments_wopi where id > $OFFICE_WOPI_MAX;" | pg_admin nextcloud >/dev/null 2>&1
  fi
  echo "drop database if exists $SCRATCH_DB with (force);" | pg_admin postgres >/dev/null 2>&1
  [ -z "$WORK" ] || rm -rf "$WORK"
}

# db_hashes <db>: "<table>|<rows>|<md5>" for every table, sorted, from the copy's own server.
db_hashes() {
  kubectl exec -i -n "$NS" "$PG_POD" -- env 'PGOPTIONS=-c default_transaction_read_only=on' psql -U nextcloud -d "$1" -At -q <<<"$HASH_SQL" | LC_ALL=C sort
}
# row_hashes <db> <table>: the md5 of every row's text, sorted (same session settings as HASH_SQL).
row_hashes() {
  kubectl exec -i -n "$NS" "$PG_POD" -- env 'PGOPTIONS=-c default_transaction_read_only=on' psql -U nextcloud -d "$1" -At -q <<<"set timezone='UTC'; set datestyle='ISO, MDY'; set extra_float_digits=1; set bytea_output='hex'; set intervalstyle='postgres'; select md5(t::text) from public.$2 t;" | LC_ALL=C sort
}

PREF_VOLATILE_DESC="the login time, the quota-used marker, the share-refresh marker and the remember-me token timestamps"
PREF_VOLATILE="(appid = 'login_token' or (appid, configkey) in (('login','lastLogin'),('files','lastSeenQuotaUsage'),('files_sharing','user_needs_share_refresh')))"
# pref_state <db>: "<count and md5 of the stable rows>|<count of the volatile rows>" (no key or value is printed).
pref_state() {
  kubectl exec -i -n "$NS" "$PG_POD" -- env 'PGOPTIONS=-c default_transaction_read_only=on' psql -U nextcloud -d "$1" -At -q <<EOF
set timezone='UTC'; set datestyle='ISO, MDY'; set extra_float_digits=1; set bytea_output='hex'; set intervalstyle='postgres';
select (select count(*)||'|'||coalesce(md5(string_agg(h, '' order by h)), '-') from (select md5(t::text) h from public.oc_preferences t where not $PREF_VOLATILE) s) || '|volatile=' || (select count(*) from public.oc_preferences where $PREF_VOLATILE);
EOF
}

# names_hash <propfind|lines>: "<http code> <count> <sha256 prefix of the sorted names>" from stdin.
# propfind: a Depth-1 multistatus body followed by "\n__HTTP__<code>" (the collection itself is skipped).
names_hash() {
  python3 -I -c '
import hashlib, sys
mode = sys.argv[1]
data = sys.stdin.buffer.read()
code = "-"
if mode == "propfind":
    import urllib.parse, xml.etree.ElementTree as ET
    data, _, c = data.rpartition(b"\n__HTTP__")
    code = c.decode()
    names = []
    try:
        for r in ET.fromstring(data).findall("{DAV:}response")[1:]:
            names.append(urllib.parse.unquote(r.find("{DAV:}href").text.rstrip("/").rsplit("/", 1)[1]).encode())
    except Exception:
        pass
else:
    names = [l for l in data.split(b"\n") if l]
names.sort()
print(code, len(names), hashlib.sha256(b"\n".join(names)).hexdigest()[:16])
' "$1"
}

# hash_stream: bodies followed by "\n__HTTP__<code>" markers on stdin; prints "<codes> <bytes> <sha256 prefix>".
hash_stream() {
  python3 -I -c '
import hashlib, re, sys
pat = re.compile(rb"\n__HTTP__(\d{3})")
h = hashlib.sha256(); n = 0; buf = b""; codes = []
while True:
    c = sys.stdin.buffer.read(1 << 20)
    if not c:
        break
    buf += c
    while True:
        m = pat.search(buf)
        if not m:
            break
        h.update(buf[:m.start()]); n += m.start(); codes.append(m.group(1).decode()); buf = buf[m.end():]
    k = len(buf) - 12
    if k > 0:
        h.update(buf[:k]); n += k; buf = buf[k:]
h.update(buf); n += len(buf)
print(",".join(codes) or "none", n, h.hexdigest()[:16])
'
}

# mkcfg <name> <webdav path, raw> [curl config lines...]: a curl config file in $WORK, so that a
# file name never appears on a command line. The path is read from stdin when <path> is "-".
mkcfg() {
  local name=$1 p=$2
  shift 2
  if [ "$p" = - ]; then p=$(cat); fi
  python3 -I -c '
import sys, urllib.parse
out, fqdn, path = sys.argv[1], sys.argv[2], sys.argv[3]
import os
base = os.environ.get("MKCFG_BASE", "remote.php/webdav/")
lines = ["url = \"https://%s/%s%s\"" % (fqdn, base, urllib.parse.quote(path, safe="/"))] + sys.argv[4:]
open(out, "w").write("\n".join(lines) + "\n")
' "$WORK/$name.cfg" "$FQDN" "$p" "$@"
}
cfg_path() { if [ "$MODE" = dev ]; then echo "/work/$1.cfg"; else echo "$WORK/$1.cfg"; fi; }

# src_sha <path on the export> (read on stdin, never on a command line): sha256 of the original's file.
src_sha() {
  src_ssh_in "sudo -n sh -c 'IFS= read -r p; sha256sum -- \"\$p\" | cut -c1-64' 2>/dev/null" 2>/dev/null
}

gw_status_wait() {
  local n
  for n in $(seq 1 60); do
    [ "$(gw_curl -o /dev/null -w '%{http_code}' "https://$FQDN/status.php" 2>/dev/null || true)" = 200 ] && return 0
    sleep 5
  done
  die "the Gateway never answered /status.php with 200"
}

# mem_summary: working set of every pod in the namespace from the kubelet summary API, in MiB.
mem_summary() {
  kubectl get --raw "/api/v1/nodes/$(kubectl get pod -n "$NS" -l app.kubernetes.io/name=nextcloud -o jsonpath='{.items[0].spec.nodeName}')/proxy/stats/summary" |
    jq -r --arg ns "$NS" '[.pods[] | select(.podRef.namespace == $ns) | "\(.podRef.name | sub("-[0-9a-f]{8,10}-[a-z0-9]{5}$"; "")): \(.memory.workingSetBytes / 1048576 | floor)"] | join(", ")'
}

# gw_curl_in: like gw_curl, but stdin is passed to curl (a streamed upload). Dev mode only.
gw_curl_in() {
  local args=(-sS --max-time "${GW_MAX_TIME:-20}" --resolve "$GW_HOST:443:$GW_IP")
  [ -f "$WORK/hdr" ] && args+=(-H @/work/hdr)
  docker run --rm -i --name "home-infra-dev-verify-put-$$-$RANDOM" --network home-infra-dev \
    -v "$WORK:/work:ro" "$CURL_IMAGE" "${args[@]}" --cacert /work/ca.crt "$@"
}

# Generator for the upload: <bytes> chunks of random data to stdout, SHA-256 written to <file>.
WRITE_GEN='
import hashlib, os, sys
left = int(sys.argv[1]); h = hashlib.sha256(); out = sys.stdout.buffer
while left > 0:
    b = os.urandom(min(left, 1 << 20)); h.update(b); out.write(b); left -= len(b)
out.flush()
open(sys.argv[2], "w").write(h.hexdigest())
'
# Names in a trash-bin PROPFIND body that start with <prefix> (one per line).
TRASH_NAMES='
import sys, urllib.parse, xml.etree.ElementTree as ET
try:
    for r in ET.fromstring(sys.stdin.buffer.read()).findall("{DAV:}response"):
        n = urllib.parse.unquote(r.find("{DAV:}href").text.rstrip("/").rsplit("/", 1)[1])
        if n.startswith(sys.argv[1]):
            print(n)
except Exception:
    pass
'

# write_test <uid> <dir>: DEV COPY ONLY. One generated file through the Gateway by WebDAV PUT
# (streamed from a generator, nothing stored on the laptop), read back, deleted, and its entry
# emptied from the trash bin (only that entry: the copy's other trash is part of the dump).
write_test() {
  local uid=$1 dir=$2 size=1342177280 name=verify-write-test.bin t0 out n entry want
  [ "$MODE" = dev ] || die "VERIFY_WRITE is for the dev copy only"
  echo "# write test (VERIFY_WRITE=1): $((size / 1048576)) MiB PUT, read back, delete, empty its trash entry. The copy changes: restore and sample put it back."
  mkcfg put "$name" 'upload-file = "-"' "header = \"Content-Length: $size\""
  mkcfg get "$name"
  mkcfg del "$name" 'request = "DELETE"'
  t0=$(now)
  out=$(python3 -I -c "$WRITE_GEN" "$size" "$WORK/put.sha" | GW_MAX_TIME=1800 gw_curl_in -K "$(cfg_path put)" -o /dev/null -w '%{http_code} %{time_total}s' 2>&1 || true)
  echo "INFO PUT: ${out##*$'\n'} (wall $(($(now) - t0)) s); working set during the upload is not sampled (one reading below)"
  check write.put-http 201 "${out%% *}"
  echo "INFO working set after the upload (MiB): $(mem_summary)"
  t0=$(now)
  out=$(GW_MAX_TIME=1800 gw_curl -K "$(cfg_path get)" -w '\n__HTTP__%{http_code}' | hash_stream)
  echo "INFO GET: $(($(now) - t0)) s"
  check "write.read-back($size bytes)" "200 $size $(cut -c1-16 <"$WORK/put.sha")" "$out"
  check write.delete-http 204 "$(gw_curl -K "$(cfg_path del)" -o /dev/null -w '%{http_code}')"
  printf 'trashbin/%s/trash/' "$uid" | MKCFG_BASE=remote.php/dav/ mkcfg tl - 'request = "PROPFIND"' 'header = "Depth: 1"'
  entry=$(gw_curl -K "$(cfg_path tl)" | python3 -I -c "$TRASH_NAMES" "$name.d")
  check write.trash-entries-for-the-file 1 "$(grep -c . <<<"$entry")"
  if [ -n "$entry" ]; then
    printf 'trashbin/%s/trash/%s' "$uid" "$entry" | MKCFG_BASE=remote.php/dav/ mkcfg td - 'request = "DELETE"'
    check write.trash-delete-http 204 "$(gw_curl -K "$(cfg_path td)" -o /dev/null -w '%{http_code}')"
  fi
  n=$(gw_curl -K "$(cfg_path tl)" | python3 -I -c "$TRASH_NAMES" "$name.d" | grep -c . || true)
  check write.trash-entries-left 0 "$n"
  # oc_filecache must be back to the dump's count. oc_files_trash: the app's permanent delete from the
  # trash bin (DAV DELETE on the trash entry) removes the file and its filecache rows but left one
  # oc_files_trash row on 35.0.3 (seen on the copy: file gone from disk, no filecache row). That
  # orphan is reported, counted, and removed by restore; it is not hidden.
  want=$(awk -F'|' '$1 == "oc_filecache" { print $2 }' "$dir/table-hashes.txt")
  check "write.oc_filecache-rows-back-to-dump" "$want" "$(pg_admin nextcloud <<<"select count(*) from oc_filecache")"
  want=$(awk -F'|' '$1 == "oc_files_trash" { print $2 }' "$dir/table-hashes.txt")
  got=$(pg_admin nextcloud <<<"select count(*) from oc_files_trash")
  check "write.oc_files_trash-rows-above-dump(orphan row of the test file)" 1 "$((got - want))"
  check "write.trash-orphan-has-no-file-on-volume" 0 "$(app_sh <<'EOF'
cd /var/www/html/data; find . -name 'verify-write-test*' | wc -l
EOF
)"
  rm -f "$WORK/put.sha"
}

# ---------------------------------------------------------------- verify: Collabora
OFFICE=nextcloud-office
OFFICE_FQDN=office.local.elmurphy.com
OFFICE_UP=0
OFFICE_WOPI_MAX=""
# Node 22 (global WebSocket) pinned by digest; it runs on the dev Docker network like the curl image.
NODE_IMAGE=${NODE_IMAGE:-node@sha256:1314fb30ec37592d5845e5a160d522c0e680972aa534549940b8d73bde88481a}
OFFICE_DOC_MIMES="'application/vnd.openxmlformats-officedocument.wordprocessingml.document','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet','application/vnd.openxmlformats-officedocument.presentationml.presentation','application/vnd.oasis.opendocument.text','application/vnd.oasis.opendocument.spreadsheet','application/vnd.oasis.opendocument.presentation'"

# Writes $WORK/ws.json (client settings), $WORK/ws101.cfg (curl upgrade request) and $WORK/contents.cfg
# (WOPI contents URL) from the token on stdin, so the token is in files only, never on a command line.
OFFICE_PREP='
import json, sys, urllib.parse
fid, inst, work, host, nc = sys.argv[1:6]
tok = sys.stdin.read().strip()
q = lambda s: urllib.parse.quote(s, safe="")
wopisrc = "http://nextcloud/index.php/apps/richdocuments/wopi/files/%s_%s" % (fid, inst)
path = "/cool/" + q(wopisrc + "?access_token=" + tok) + "/ws?WOPISrc=" + q(wopisrc) + "&compat=/ws"
json.dump({"host": host, "path": path, "wopisrc": wopisrc, "token": tok, "timeout": 40}, open(work + "/ws.json", "w"))
open(work + "/ws101.cfg", "w").write("\n".join([
    "url = \"https://%s%s\"" % (host, path), "http1.1", "include",
    "header = \"Connection: Upgrade\"", "header = \"Upgrade: websocket\"", "header = \"Sec-WebSocket-Version: 13\"",
    "header = \"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\"", "header = \"Origin: https://%s\"" % nc]) + "\n")
open(work + "/contents.cfg", "w").write("url = \"https://%s/index.php/apps/richdocuments/wopi/files/%s_%s/contents?access_token=%s\"\n" % (nc, fid, inst, tok))
'

# Node client: load command over a WebSocket, prints one line of classes (no frame content, no names).
OFFICE_WS_JS='
const fs = require("fs");
const c = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
const t0 = Date.now();
let kind = "-", err = "-", opened = false, got = false, loaded = false, parts = 0, fin = false, frames = 0;
const ws = new WebSocket("wss://" + c.host + c.path);
const done = (why) => {
  if (fin) return; fin = true;
  console.log("opened=" + opened + " status=" + kind + " parts=" + parts + " loaded=" + loaded + " error=" + err + " why=" + why + " ms=" + (Date.now() - t0) + " frames=" + frames);
  try { ws.close(1000); } catch (e) {}
  setTimeout(() => process.exit(got ? 0 : 1), 300);
};
setTimeout(() => done("timeout"), (c.timeout || 40) * 1000);
ws.onopen = () => { opened = true; ws.send("coolclient 0.1"); ws.send("load url=" + encodeURIComponent(c.wopisrc + "?access_token=" + c.token) + " lang=en-US"); };
ws.onmessage = (ev) => {
  if (typeof ev.data !== "string") return;
  frames++;
  const m = ev.data.match(/^([a-z]+):?/), cls = m ? m[1] : "text";
  if (cls === "status" && !got) {
    got = true;
    const t = ev.data.match(/"type"\s*:\s*"(\w+)"/);
    kind = t ? t[1] : "?";
    parts = (ev.data.match(/"visible"/g) || []).length;
    setTimeout(() => done("status-received"), 1500);
  }
  if (cls === "loaded") loaded = true;
  if (cls === "error" && err === "-") { const k = ev.data.match(/kind=(\S+)/); err = k ? k[1] : "unknown"; }
};
ws.onerror = () => { if (err === "-") err = "socket-error"; };
ws.onclose = (e) => done("closed code=" + e.code);
'

# Opening a document makes Collabora lock it through WOPI (a POST to wopi/files/<id>); the lock touches
# the file's etag and the etags of its parent folders up to the storage root (measured: only etag
# values change; row count, size and mtime do not). verify takes a snapshot of every "fileid|etag"
# before the load and puts the changed etags back afterwards, printing how many and what class
# (never an id or a name).
office_etag_snapshot() { pg_admin nextcloud <<<"select fileid||'|'||coalesce(etag,'') from oc_filecache order by fileid" >"$WORK/etags.before"; }
office_etag_restore() { # prints the number of etags put back
  [ -s "$WORK/etags.before" ] || { echo 0; return 0; }
  pg_admin nextcloud <<<"select fileid||'|'||coalesce(etag,'') from oc_filecache order by fileid" >"$WORK/etags.after"
  python3 -I -c '
import sys
b = dict(l.rstrip("\n").split("|", 1) for l in open(sys.argv[1]) if "|" in l)
a = dict(l.rstrip("\n").split("|", 1) for l in open(sys.argv[2]) if "|" in l)
rows = [(k, b[k]) for k in a if k in b and a[k] != b[k]]
if not all(c in "0123456789abcdef" for _, e in rows for c in e):
    sys.exit("unexpected etag characters")
for k, e in rows:
    print("update oc_filecache set etag = %s where fileid = %s;" % ("'"'"'" + e + "'"'"'", int(k)))
' "$WORK/etags.before" "$WORK/etags.after" >"$WORK/etags.sql"
  grep -c . "$WORK/etags.sql" || true
  [ ! -s "$WORK/etags.sql" ] || pg_admin nextcloud <"$WORK/etags.sql" >/dev/null
  rm -f "$WORK/etags.before" "$WORK/etags.after" "$WORK/etags.sql"
}

# office_wait: up to 120 s for the Deployment to have its one pod ready.
office_wait() {
  local n r
  for n in $(seq 1 24); do
    r=$(kubectl get deploy "$OFFICE" -n "$NS" -o jsonpath='{.status.readyReplicas}/{.status.updatedReplicas}/{.spec.replicas}' 2>/dev/null || true)
    [ "$r" = 1/1/1 ] && return 0
    sleep 5
  done
  return 1
}

# app_curl <curl args>: curl from inside the app pod (its image carries curl).
app_curl() { kubectl exec -n "$NS" "deploy/$DEP" -c nextcloud -- curl -sS -m 10 "$@" 2>/dev/null; }
# src_get <words>: src_run, retried once (SSH to docker-host times out now and then).
src_get() { src_run "$@" || { sleep 3; src_run "$@"; }; }

OFFICE_URLS_SQL="select configkey||'='||configvalue from oc_appconfig where appid='richdocuments' and configkey in ('wopi_url','wopi_callback_url','public_wopi_url') order by 1"

office_static() {
  local a b wurl
  echo "# Collabora ($OFFICE): up, the original's version, wired as the original is"
  check office.stored-urls-equal-dump "$(pg_admin "$SCRATCH_DB" <<<"$OFFICE_URLS_SQL" | paste -sd, -)" "$(pg_admin nextcloud <<<"$OFFICE_URLS_SQL" | paste -sd, -)"
  if office_wait; then OFFICE_UP=1; else OFFICE_UP=0; fi
  check office.deployment-ready 1 "$OFFICE_UP"
  if [ "$OFFICE_UP" != 1 ]; then
    echo "INFO Collabora is not ready after 120 s: the other Collabora checks need it and are skipped"
    return 0
  fi
  if [ "$SOURCE_STOPPED" = 1 ]; then
    check office.image-equal-original "$(source_image nextcloud-office)" "$(timeout 30 kubectl get "deploy/$OFFICE" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')"
    b=$(app_curl http://nextcloud-office:9980/hosting/capabilities | jq -r 'if ([.productName, .productVersion, .productVersionHash] | all(type == "string" and length > 0)) then "yes" else "no" end' || true)
    check office.capabilities-present yes "$b"
    b=$(app_curl http://nextcloud-office:9980/hosting/discovery | grep -o 'urlsrc="https\?://[^/"]*' | sort -u || true)
    check office.discovery-advertises-copy-host "urlsrc=\"https://$OFFICE_FQDN" "$b"
  else
    a=$(src_get docker exec nextcloud curl -fsS -m 10 http://nextcloud-office:9980/hosting/capabilities | jq -c '[.productName, .productVersion, .productVersionHash]' || true)
    b=$(app_curl http://nextcloud-office:9980/hosting/capabilities | jq -c '[.productName, .productVersion, .productVersionHash]' || true)
    check office.capabilities-product-version-hash-equal-original "$a" "$b"
    echo "INFO capabilities differ between original and copy only in serverId and productKitVersionHash (the arm64 image's kit build id; measured), not compared"
    a=$(src_get docker exec nextcloud curl -fsS -m 10 http://nextcloud-office:9980/hosting/discovery | grep -o 'urlsrc="https\?://[^/"]*' | sort | uniq -c | tr -s ' ' || true)
    b=$(app_curl http://nextcloud-office:9980/hosting/discovery | grep -o 'urlsrc="https\?://[^/"]*' | sort | uniq -c | tr -s ' ' || true)
    check office.discovery-urlsrc-hosts-equal-original "$a" "$b"
  fi
  wurl=$(pg_admin nextcloud <<<"select configvalue from oc_appconfig where appid='richdocuments' and configkey='wopi_url'")
  check office.app-reaches-stored-wopi_url-capabilities 200 "$(app_curl -o /dev/null -w '%{http_code}' "$wurl/hosting/capabilities" || true)"
  GW_HOST=$OFFICE_FQDN
  check office.gateway-capabilities-http-verified-tls 200 "$(gw_curl -o /dev/null -w '%{http_code}' "https://$OFFICE_FQDN/hosting/capabilities" || true)"
  echo "INFO response headers on the Collabora route: $(gw_curl -D - -o /dev/null "https://$OFFICE_FQDN/hosting/capabilities" | tr -d '\r' | awk -F: 'NR > 1 && NF > 1 { printf "%s ", tolower($1) }' || true)"
  GW_HOST=$FQDN
}

# office_vsha <uid> <base64 of the path under files/>: first 16 hex of the file's SHA-256 on the volume.
office_vsha() {
  app_sh 2>/dev/null <<EOS | cut -c1-16
cd /var/www/html/data/$1/files && sha256sum -- "\$(printf %s '$2' | base64 -d | sed 's#^files/##')" | cut -c1-64
EOS
}

# office_logcount <egrep pattern>: lines of the app's access log matching (counts only, nothing printed).
office_logcount() {
  kubectl logs -n "$NS" "deploy/$DEP" -c nextcloud --tail=-1 2>/dev/null | grep -c -E "$1" || true
}

# office_load <uid> <dir>: one document through Collabora, nothing saved (see the echo below).
office_load() {
  local uid=$1 dir=$2 doc fid size b64 inst tok out vsha vsha2 oip want i n pat_ci pat_ct pat_uc pat_save
  local ci0 ct0 uc0 sv0 ci1 ct1 uc1 sv1
  if [ "$OFFICE_UP" != 1 ]; then echo "INFO document load skipped: Collabora is not ready"; return 0; fi
  echo "# a real document load: WOPI token from the copy, WebSocket through the Gateway on $OFFICE_FQDN (verified TLS), load command, status frames; nothing is saved"
  doc=$(pg_admin nextcloud <<EOF
select f.fileid||'|'||f.size||'|'||replace(encode(convert_to(f.path,'UTF8'),'base64'), E'\n', '') from oc_filecache f join oc_mimetypes m on m.id=f.mimetype where f.storage=(select numeric_id from oc_storages where id like 'home::%') and f.path like 'files/%' and f.size>0 and m.mimetype in ($OFFICE_DOC_MIMES) order by f.size, f.fileid limit 1
EOF
)
  check office.copy-has-an-office-document yes "$([ -n "$doc" ] && echo yes || echo no)"
  [ -n "$doc" ] || return 0
  fid=${doc%%|*}; b64=${doc#*|}; size=${b64%%|*}; b64=$(tr -d '\n ' <<<"${b64#*|}")
  echo "INFO the smallest office document of the user is used: $size bytes (id and name not printed)"
  inst=$(app_sh <<'EOS'
cd /var/www/html && php occ config:system:get instanceid
EOS
)
  oip=$(kubectl get pod -n "$NS" -l "app.kubernetes.io/name=$OFFICE" -o jsonpath='{.items[0].status.podIP}')
  office_etag_snapshot
  OFFICE_WOPI_MAX=$(pg_admin nextcloud <<<"select coalesce(max(id),0) from oc_richdocuments_wopi")
  out=$(gw_curl -H 'OCS-APIRequest: true' -H 'Content-Type: application/json' -X POST -d "{\"fileId\":$fid}" "https://$FQDN/index.php/apps/richdocuments/token" 2>/dev/null || true)
  tok=$(jq -r '.token // empty' <<<"$out" 2>/dev/null || true)
  check office.token-length-and-urlsrc-host "32 https://$OFFICE_FQDN" "${#tok} $(jq -r '.urlSrc // ""' <<<"$out" 2>/dev/null | sed -E 's#^(https?://[^/]+).*#\1#')"
  out=
  [ -n "$tok" ] || return 0
  printf %s "$tok" | python3 -I -c "$OFFICE_PREP" "$fid" "$inst" "$WORK" "$OFFICE_FQDN" "$FQDN"
  tok=
  printf '%s' "$OFFICE_WS_JS" >"$WORK/ws.js"
  # the user's own credential is not sent with the WOPI requests below
  mv "$WORK/hdr" "$WORK/hdr.keep"
  vsha=$(office_vsha "$uid" "$b64")
  pat_ci="^$oip .*\"GET /index.php/apps/richdocuments/wopi/files/${fid}_[a-z0-9]+\\?access_token=[^ ]* HTTP/[0-9.]+\" 200 "
  pat_ct="^$oip .*\"GET /index.php/apps/richdocuments/wopi/files/${fid}_[a-z0-9]+/contents\\?access_token=[^ ]* HTTP/[0-9.]+\" 200 "
  pat_uc="\"GET /apps/richdocuments/settings/userconfig/[^ ]* HTTP/[0-9.]+\" 200 "
  pat_save="\"POST /index.php/apps/richdocuments/wopi/files/${fid}_[a-z0-9]+/contents"
  ci0=$(office_logcount "$pat_ci"); ct0=$(office_logcount "$pat_ct"); uc0=$(office_logcount "$pat_uc"); sv0=$(office_logcount "$pat_save")

  GW_HOST=$OFFICE_FQDN
  out=$(GW_MAX_TIME=5 gw_curl -i -K "$(cfg_path ws101)" 2>/dev/null | head -1 | tr -d '\r' || true)
  GW_HOST=$FQDN
  echo "  websocket upgrade on a real document URL through the Gateway, first response line: $out"
  check office.gateway-websocket-101 101 "$(awk '{ print $2 }' <<<"$out")"

  if [ "$MODE" = dev ]; then
    out=$(docker run --rm --name "home-infra-dev-verify-ws-$$-$RANDOM" --network home-infra-dev --add-host "$OFFICE_FQDN:$GW_IP" \
      -v "$WORK:/work:ro" -e NODE_EXTRA_CA_CERTS=/work/ca.crt "$NODE_IMAGE" node /work/ws.js /work/ws.json 2>"$WORK/ws.err" || true)
  else
    out=$(node "$WORK/ws.js" "$WORK/ws.json" 2>"$WORK/ws.err" || true)
  fi
  echo "  load result (classes only): $out; client stderr $(wc -c <"$WORK/ws.err" | tr -d ' ') bytes"
  check office.ws-load-opened-loaded-no-error "opened=true loaded=true error=-" "$(sed -E 's/^(opened=[a-z]+) .*(loaded=[a-z]+) (error=[^ ]+) .*/\1 \2 \3/' <<<"$out")"
  check office.ws-load-status-frame yes "$(grep -q -E ' status=[a-z]+ ' <<<"$out" && ! grep -q ' status=- ' <<<"$out" && echo yes || echo no)"

  # Collabora's own requests to the app, from the Collabora pod's address, 200: the callback to http://nextcloud
  sleep 2
  ci1=$(office_logcount "$pat_ci"); ct1=$(office_logcount "$pat_ct"); uc1=$(office_logcount "$pat_uc"); sv1=$(office_logcount "$pat_save")
  check office.callback-checkfileinfo-from-collabora-200 yes "$([ "$ci1" -gt "$ci0" ] && echo yes || echo no)"
  check office.callback-contents-from-collabora-200 yes "$([ "$ct1" -gt "$ct0" ] && echo yes || echo no)"
  check office.settings-fetch-via-public-name-200 yes "$([ "$uc1" -gt "$uc0" ] && echo yes || echo no)"
  check office.nothing-saved-no-POST-contents 0 "$((sv1 - sv0))"
  echo "INFO app access-log lines added by the load: checkfileinfo $((ci1 - ci0)), contents $((ct1 - ct0)), settings fetch via the public name $((uc1 - uc0)), saves $((sv1 - sv0))"
  # the endpoint Collabora read, read again with a fresh token through the Gateway: bytes equal the file on the volume
  GW_HOST=$FQDN
  got=$(gw_curl -K "$(cfg_path contents)" -w '\n__HTTP__%{http_code}' 2>/dev/null | hash_stream)
  check "office.wopi-contents-equal-volume-file($size bytes)" "200 $size $vsha" "$got"
  echo "INFO working set right after the load (MiB): $(mem_summary)"

  # Collabora unloads the document and releases its WOPI lock once the view is gone; wait for that
  # before the token rows are removed (an unlock needs its row).
  want=$(awk -F'|' '$1 == "oc_files_lock" { print $2 }' "$dir/table-hashes.txt")
  for i in $(seq 1 45); do
    n=$(pg_admin nextcloud <<<"select count(*) from oc_files_lock")
    [ "$n" = "$want" ] && break
    sleep 2
  done
  check office.wopi-lock-released-after-close "$want" "$n"
  vsha2=$(office_vsha "$uid" "$b64")
  check office.document-on-volume-unchanged "$vsha" "$vsha2"
  n=$(office_etag_restore)
  echo "INFO oc_filecache: $n etag value(s) changed by the document's lock (the document, its parent folders, the storage root) put back to what they were before the load; no other column changed"
  n=$(pg_admin nextcloud <<<"with d as (delete from oc_richdocuments_wopi where id > $OFFICE_WOPI_MAX returning 1) select count(*) from d")
  OFFICE_WOPI_MAX=""
  echo "INFO oc_richdocuments_wopi: $n token row(s) created by the load, removed again (class: WOPI access tokens, values never read)"
  want=$(awk -F'|' '$1 == "oc_richdocuments_wopi" { print $2 }' "$dir/table-hashes.txt")
  check office.richdocuments_wopi-rows-back-to-dump "$want" "$(pg_admin nextcloud <<<"select count(*) from oc_richdocuments_wopi")"
  mv "$WORK/hdr.keep" "$WORK/hdr"
  rm -f "$WORK/ws.json" "$WORK/ws.js" "$WORK/ws101.cfg" "$WORK/contents.cfg" "$WORK/ws.err"
}

# tables_bad <scratch file> <copy file>: tables that differ from the dump, except the self-changing ones and oc_preferences.
tables_bad() {
  awk -F'|' -v self=" $SELF_CHANGING oc_preferences " 'NR == FNR { h[$1] = $2 "|" $3; next } !index(self, " " $1 " ") && h[$1] != $2 "|" $3 { printf "%s ", $1; n++ } END { print "" }' "$2" "$1"
}

# class_rows <db> <table> <class sql>: "<md5 of the row>|<class>" for every row, sorted.
class_rows() {
  kubectl exec -i -n "$NS" "$PG_POD" -- env 'PGOPTIONS=-c default_transaction_read_only=on' psql -U nextcloud -d "$1" -At -q <<<"set timezone='UTC'; set datestyle='ISO, MDY'; set extra_float_digits=1; set bytea_output='hex'; set intervalstyle='postgres'; select md5(t::text) || '|' || ($3) from public.$2 t;" | LC_ALL=C sort
}
# class_counts: "<md5>|<class>" lines on stdin to "class=n class=n".
class_counts() { cut -d'|' -f2- | LC_ALL=C sort | uniq -c | awk '{ printf "%s%s=%s", (NR > 1 ? " " : ""), $2, $1 }'; }

# What the write test leaves in the database until the next restore (measured twice on 35.0.3, by
# class and count; no name is read): in oc_filecache the mtime, etag and size of the storage root,
# the files root and two trash-bin folders; one orphan oc_files_trash row; two queued background
# jobs; one mime type for the test file's extension. write_delta checks exactly that against the
# dump, so any other change in these four tables still fails.
WRITE_TABLES="oc_filecache oc_files_trash oc_jobs oc_mimetypes"
write_delta() {
  local t gone new cls
  echo "# the four tables the write test touches: only its measured changes may differ from the dump"
  while IFS='|' read -r t gone new cls; do
    class_rows "$SCRATCH_DB" "$t" "$cls" >"$WORK/wd-dump.txt"
    class_rows nextcloud "$t" "$cls" >"$WORK/wd-copy.txt"
    check "write.$t.dump-rows-changed-or-gone" "$gone" "$(comm -23 "$WORK/wd-dump.txt" "$WORK/wd-copy.txt" | class_counts)"
    check "write.$t.rows-new-or-changed" "$new" "$(comm -13 "$WORK/wd-dump.txt" "$WORK/wd-copy.txt" | class_counts)"
  done <<'EOT'
oc_filecache|files-root=1 storage-root=1 trashbin-tree=2|files-root=1 storage-root=1 trashbin-tree=2|case when path = '' then 'storage-root' when path = 'files' then 'files-root' when path = 'files_trashbin' or path like 'files_trashbin/%' then 'trashbin-tree' else 'other' end
oc_files_trash||row=1|'row'
oc_jobs||OC\Command\CommandJob=1 OC\FilesMetadata\Job\UpdateSingleMetadata=1|class
oc_mimetypes||application/x-bin=1|mimetype
EOT
  rm -f "$WORK/wd-dump.txt" "$WORK/wd-copy.txt"
}

# Resolve first so only a TCP connect timeout (Linux ETIMEDOUT) counts as closed.
probe_egress() {
  # shellcheck disable=SC2016 # PHP runs inside the app pod
  timeout 20 kubectl exec -n "$NS" "deploy/$DEP" -c nextcloud -- php -r '
    $ip = gethostbyname($argv[1]);
    if (!filter_var($ip, FILTER_VALIDATE_IP, FILTER_FLAG_IPV4)) {
      echo "error\n";
      exit;
    }
    $socket = @stream_socket_client("tcp://" . $ip . ":" . $argv[2], $errno, $err, 3);
    if ($socket) { fclose($socket); echo "open\n"; }
    else { echo $errno === 110 ? "closed\n" : "error\n"; }
  ' "$1" "$2" </dev/null 2>/dev/null || echo error
}

# The office image has OpenSSL but no shell or TCP probe. OCSP runs its own
# connect deadline; the laptop guard cannot establish a result. Keep the
# command output private and require kubectl to report the remote exit.
office_probe_exec() {
  local probe_rc=0
  office_probe_output=$(timeout 20 kubectl exec -n "$NS" "deploy/$OFFICE" -c office -- openssl "$@" </dev/null 2>&1) || probe_rc=$?
  [ "$probe_rc" = 1 ] && [[ "$office_probe_output" == *$'\ncommand terminated with exit code 1' ]]
}

# Resolve a nonlocal IPv4 bind address without making a public connection.
# In OpenSSL 3.5.7, this bind error occurs after lookup and before connect.
office_resolves() {
  local office_probe_output
  office_probe_exec s_client -4 -bind "$1:0" -connect 127.0.0.1:9 &&
    grep -qE '^[[:xdigit:]]+:error:[[:xdigit:]]+:system library:BIO_bind:Cannot assign requested address:' <<<"$office_probe_output"
}

probe_office_egress() {
  local office_probe_output cert=/etc/ssl/certs/ca-certificates.crt
  if ! office_probe_exec ocsp -issuer "$cert" -cert "$cert" -url "http://$1:$2/" \
    -proxy '' -timeout 3 -noverify -no_nonce; then
    echo error
  elif ! grep -qx 'Error querying OCSP responder' <<<"$office_probe_output"; then
    echo error
  elif grep -qE '^[[:xdigit:]]+:error:[[:xdigit:]]+:HTTP routines:OSSL_HTTP_REQ_CTX_exchange:error receiving:' <<<"$office_probe_output"; then
    echo open
  # OpenSSL also retries refusals and failed lookups until this deadline.
  # The name probe needs a separate DNS control; refusal can still look closed.
  elif grep -qE '^[[:xdigit:]]+:error:[[:xdigit:]]+:BIO routines:BIO_do_connect_retry:connect timeout:' <<<"$office_probe_output"; then
    echo closed
  else
    echo error
  fi
}

check_office_egress() {
  local local_probe address_probe=error name_probe=error
  local_probe=$(probe_office_egress 127.0.0.1 9980)
  check office.net.local-probe open "$local_probe"
  if [ "$local_probe" = open ]; then
    address_probe=$(probe_office_egress 1.1.1.1 443)
    if office_resolves example.com; then
      name_probe=$(probe_office_egress example.com 443)
    fi
  fi
  check office.net.public-address-is-blocked closed "$address_probe"
  check office.net.public-name-is-blocked closed "$name_probe"
}

cmd_verify() {
  local dir=${1:-} t0 f n want got uid tok out sf scratch copy t miss new bad
  for f in nextcloud.dump html-tree.sha data-manifest.sha table-hashes.txt record.txt status-source.txt; do
    [ -f "$dir/$f" ] || die "no complete dump in $dir ($f is missing; run dump first)"
  done
  need kubectl ssh jq shasum openssl python3
  FAILS=0
  t0=$(now)
  gw_setup "$FQDN"
  trap verify_cleanup EXIT
  umask 077

  echo "# the dump against its record"
  check dump-sha256-equals-record "$(kv dump.sha256 "$dir/record.txt")" "$(shasum -a 256 <"$dir/nextcloud.dump" | cut -c1-64)"
  echo "# readiness: rollout, then the health path through the Gateway (503 until the pod is ready)"
  timeout 330 kubectl rollout status "deploy/$DEP" -n "$NS" --timeout=300s >/dev/null || die "the app is not rolled out"
  gw_status_wait
  echo "flux Kustomization $KS spec.suspend=$(kubectl get ks "$KS" -n flux-system -o jsonpath='{.spec.suspend}')"

  echo "# status.php: original (inside its container) against the copy (through the Gateway)"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    source_check_exited nextcloud nextcloud-cron nextcloud-office
    check status.copy-vs-dump "$(cat "$dir/status-source.txt")" "$(gw_curl "https://$FQDN/status.php" | status_fields)"
  else
    sf=$(src_run docker exec nextcloud curl -fsS http://localhost/status.php | status_fields)
    check status.original-now-vs-dump "$(cat "$dir/status-source.txt")" "$sf"
    check status.copy-vs-original "$sf" "$(gw_curl "https://$FQDN/status.php" | status_fields)"
  fi

  echo "# database: the dump is restored into a scratch database in the copy's own server and rendered by the same binary as the copy"
  printf 'drop database if exists %s with (force);\ncreate database %s owner nextcloud;\n' "$SCRATCH_DB" "$SCRATCH_DB" | pg_admin postgres >/dev/null
  kubectl exec -i -n "$NS" "$PG_POD" -- pg_restore -U nextcloud -d "$SCRATCH_DB" --exit-on-error --single-transaction <"$dir/nextcloud.dump" >/dev/null 2>&1 || die "scratch restore failed"
  scratch="$WORK/scratch.txt"; copy="$WORK/copy.txt"
  db_hashes "$SCRATCH_DB" >"$scratch"
  db_hashes nextcloud >"$copy"
  check tables.recorded-vs-scratch-render "0" "$(diff <(LC_ALL=C sort "$dir/table-hashes.txt") "$scratch" | grep -c '^[<>]' || true)"
  bad=$(awk -F'|' -v self=" $SELF_CHANGING oc_preferences " 'NR == FNR { h[$1] = $2 "|" $3; next } !index(self, " " $1 " ") && h[$1] != $2 "|" $3 { printf "%s ", $1; n++ } END { print "" }' "$copy" "$scratch")
  check "tables.rows-and-hash-equal-dump($(($(wc -l <"$scratch" | tr -d ' ') - $(wc -w <<<"$SELF_CHANGING") - 1)) tables)" "" "${bad% }"
  # oc_preferences: the app updates a few login-bookkeeping values whenever anyone signs in (this
  # script's own authenticated reads included). Those rows must still exist (same count); every
  # other row must equal the dump.
  check "oc_preferences.stable-rows-equal-dump" "$(pref_state "$SCRATCH_DB")" "$(pref_state nextcloud)"
  echo "INFO oc_preferences: values of $PREF_VOLATILE_DESC change on sign-in (values only; the rows stay)"
  for t in $SELF_CHANGING; do
    row_hashes "$SCRATCH_DB" "$t" >"$WORK/rows-dump.txt"
    row_hashes nextcloud "$t" >"$WORK/rows-copy.txt"
    miss=$(comm -23 "$WORK/rows-dump.txt" "$WORK/rows-copy.txt" | wc -l | tr -d ' ')
    new=$(comm -13 "$WORK/rows-dump.txt" "$WORK/rows-copy.txt" | wc -l | tr -d ' ')
    check "self-changing.$t.dump-rows-all-present" 0 "$miss"
    echo "INFO $t: $new row(s) added since the dump (audit rows of the app's own start or of an earlier verify's temporary app password; measured)"
  done
  echo "INFO original's live counts, context only (it keeps running): $(src_run docker exec -e 'PGOPTIONS=-c default_transaction_read_only=on' "$SRC_PG" psql -U nextcloud -d nextcloud -At -c "select 'oc_job_runs='||(select count(*) from oc_job_runs)||' oc_filecache='||(select count(*) from oc_filecache)||' oc_authtoken='||(select count(*) from oc_authtoken)")"

  office_static

  echo "# html volume (read from the running app pod)"
  app_sh >"$WORK/pod-tree.sha" <<'EOF'
cd /var/www/html && find . -path ./data -prune -o -path ./nextcloud-init-sync.lock -prune -o \( -type f -o -type l \) -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum 2>/dev/null
EOF
  check html-tree-equals-source-list "$(shasum -a 256 <"$dir/html-tree.sha" | cut -c1-64)" "$(shasum -a 256 <"$WORK/pod-tree.sha" | cut -c1-64)"
  if ! cmp -s "$dir/html-tree.sha" "$WORK/pod-tree.sha"; then
    echo "INFO paths whose hash differs from the source list (class, count; < only in dump, > only on volume):"
    diff "$dir/html-tree.sha" "$WORK/pod-tree.sha" | awk '/^[<>]/ { split(substr($0, 69), a, "/"); print $1, a[2] "/" a[3] }' | sort | uniq -c | sort -rn | head -8 || true
    # (diff exits 1 when the lists differ: under pipefail that must not end verify)
  fi
  check config.php-equals-dump "$(grep -F '  ./config/config.php' "$dir/html-tree.sha" | cut -c1-64)" "$(grep -F '  ./config/config.php' "$WORK/pod-tree.sha" | cut -c1-64)"
  check custom_apps-equals-dump "$(grep -F '  ./custom_apps/' "$dir/html-tree.sha" | shasum -a 256 | cut -c1-16) $(grep -cF '  ./custom_apps/' "$dir/html-tree.sha")" \
    "$(grep -F '  ./custom_apps/' "$WORK/pod-tree.sha" | shasum -a 256 | cut -c1-16) $(grep -cF '  ./custom_apps/' "$WORK/pod-tree.sha")"

  echo "# data directory on the volume against the dump's manifest (the three log files are not part of it)"
  app_sh >"$WORK/pod-data.sha" <<'EOF'
cd /var/www/html/data && find . -type f ! -path ./nextcloud.log ! -path './nextcloud.log.*' -print0 | xargs -0 -r sha256sum | LC_ALL=C sort
EOF
  out=$(awk 'NR == FNR { m[substr($0, 67)] = substr($0, 1, 64); next } { p = substr($0, 67); if (!(p in m)) extra++; else if (m[p] != substr($0, 1, 64)) changed++; seen[p] = 1 } END { for (p in m) if (!(p in seen)) missing++; print changed + 0, missing + 0, extra + 0 }' "$dir/data-manifest.sha" "$WORK/pod-data.sha")
  check data.changed-and-missing-files "0 0" "${out% *}"
  echo "INFO data: files on the volume that are not in the manifest: ${out##* } (class: created by the app after the dump, e.g. an empty marker or cache; none counts as a failure, a missing or changed file does)"
  check data.manifest-count "$(kv data.files "$dir/record.txt")" "$(grep -c . "$WORK/pod-data.sha")"

  echo "# file cache against the files on the volume (the user's files/ tree; files only, no scan)"
  want=$(pg_admin nextcloud <<'EOF'
select count(*)||' '||coalesce(sum(size),0) from oc_filecache where storage=(select numeric_id from oc_storages where id like 'home::%') and path like 'files/%' and mimetype<>(select id from oc_mimetypes where mimetype='httpd/unix-directory');
EOF
)
  got=$(app_sh <<'EOF'
cd /var/www/html/data
for d in */; do [ -d "${d}files" ] && u=${d%/}; done
find "$u/files" -type f -printf '%s\n' | awk '{ n++; s += $1 } END { print n + 0, s + 0 }'
EOF
)
  check filecache-vs-volume "$want" "$got"

  echo "# through the Gateway (verified TLS, mode=$MODE), unauthenticated"
  check login-page-http "200" "$(gw_curl -o /dev/null -w '%{http_code}' "https://$FQDN/login")"
  check webdav-unauthenticated-http "401" "$(gw_curl -X PROPFIND -o /dev/null -w '%{http_code}' "https://$FQDN/remote.php/dav/")"
  # Both hostnames, both paths. Cilium writes the listener port into the Location (same origin as
  # the default port): exactly one ":443/" after the host is dropped; status, scheme, host and
  # path must otherwise match exactly.
  for h in nextcloud.local.elmurphy.com owncloud.local.elmurphy.com; do
    GW_HOST=$h
    for t in caldav carddav; do
      out=$(gw_curl -o /dev/null -w '%{http_code} %{redirect_url}' "https://$h/.well-known/$t")
      out=${out/:443\//\/}
      check "well-known.$h.$t" "301 https://$h/remote.php/dav" "$out"
    done
  done
  GW_HOST=$FQDN
  echo "INFO security headers on the login page: $(gw_curl -D - -o /dev/null "https://$FQDN/login" | tr -d '\r' | awk -F: 'tolower($1) ~ /^(strict-transport-security|x-frame-options|x-content-type-options|referrer-policy|x-robots-tag|x-permitted-cross-domain-policies|content-security-policy)$/ { printf "%s ", tolower($1) }')"

  echo "# authenticated reads: a temporary app password on the copy only (removed by the exit trap)"
  out=$(app_sh <<'EOF'
cd /var/www/html
uid=$(php occ user:list --output=json | php -r '$a=json_decode(stream_get_contents(STDIN),true); echo array_key_first($a);')
echo "$uid"
php occ user:auth-tokens:add -n --no-warnings "$uid" --name verify-temporary 2>/dev/null | tail -1
EOF
)
  TOKEN_MADE=1
  uid=$(sed -n 1p <<<"$out")
  tok=$(tail -1 <<<"$out")
  [ "${#tok}" -ge 32 ] || die "no app password was created"
  (umask 077; printf 'Authorization: Basic %s\n' "$(printf %s "$uid:$tok" | base64 | tr -d '\n')" >"$WORK/hdr")
  tok=; out=
  echo "credential: header file in a mode-700 temp dir; never printed, never in a URL or on a command line"

  mkcfg propfind "" 'request = "PROPFIND"' 'header = "Depth: 1"'
  got=$(gw_curl -K "$(cfg_path propfind)" -w '\n__HTTP__%{http_code}' | names_hash propfind)
  want=$(pg_admin nextcloud <<'EOF' | names_hash lines
select name from oc_filecache where storage=(select numeric_id from oc_storages where id like 'home::%') and parent=(select fileid from oc_filecache where storage=(select numeric_id from oc_storages where id like 'home::%') and path='files');
EOF
)
  check "propfind-root-depth1(code count name-hash)" "207 ${want#* }" "$got"

  app_sh >"$WORK/files.txt" <<'EOF'
cd /var/www/html/data
for d in */; do [ -d "${d}files" ] && u=${d%/}; done
cd "$u/files" && find . -type f -size +0 -printf '%s\t%P\n' | sort -n
EOF
  n=$(grep -c "$(printf '^[0-9]*\t')" "$WORK/files.txt")
  {
    sed -n "${n}p" "$WORK/files.txt"
    sed -n "$(((n + 1) / 2))p" "$WORK/files.txt"
    sed -n 1p "$WORK/files.txt"
  } >"$WORK/pick.txt"
  local i=0 size rel half
  while IFS=$'\t' read -r size rel; do
    i=$((i + 1))
    half=$((size / 2))
    want=$(printf '%s\n' "$SRC_DATA/$uid/files/$rel" | src_sha)
    printf '%s' "$rel" | mkcfg whole -
    printf '%s' "$rel" | mkcfg r1 - "range = \"0-$((half - 1))\""
    printf '%s' "$rel" | mkcfg r2 - "range = \"$half-\""
    got=$(gw_curl -K "$(cfg_path whole)" -w '\n__HTTP__%{http_code}' | hash_stream)
    check "file$i.whole($size bytes)" "200 $size ${want:0:16}" "$got"
    got=$({ gw_curl -K "$(cfg_path r1)" -w '\n__HTTP__%{http_code}'; gw_curl -K "$(cfg_path r2)" -w '\n__HTTP__%{http_code}'; } | hash_stream)
    check "file$i.two-ranges($size bytes)" "206,206 $size ${want:0:16}" "$got"
  done <"$WORK/pick.txt"
  check pick-count 3 "$i"

  got=$(gw_curl -H 'OCS-APIRequest: true' "https://$FQDN/ocs/v2.php/cloud/user?format=json" | jq -r .ocs.data.id | tr -d '\n' | openssl md5 | awk '{print $NF}')
  check ocs.user-id-md5 "$(pg_admin nextcloud <<<"select md5(uid) from oc_users")" "$got"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    if [ -f "$dir/version-string-source.txt" ]; then
      sf=$(cat "$dir/version-string-source.txt")
    else
      sf=$(source_image_tag "$(source_image nextcloud)")
      sf=${sf%-apache}
    fi
  else
    sf=$(src_run docker exec nextcloud curl -fsS http://localhost/status.php | jq -r .versionstring)
  fi
  check ocs.version "$sf" "$(gw_curl -H 'OCS-APIRequest: true' "https://$FQDN/ocs/v2.php/cloud/capabilities?format=json" | jq -r .ocs.data.version.string)"
  echo "INFO working set during verify (MiB, kubelet summary API): $(mem_summary)"
  office_load "$uid" "$dir"
  if [ "${VERIFY_WRITE:-0}" = 1 ]; then write_test "$uid" "$dir"; fi
  rm -f "$WORK/hdr" "$WORK/files.txt" "$WORK/pick.txt" "$WORK"/*.cfg

  echo "# the temporary app password is removed again"
  got=$(remove_token | tail -1)
  TOKEN_MADE=0
  check authtoken-count-back-to-dump "$(awk -F'|' '$1 == "oc_authtoken" { print $2 }' "$dir/table-hashes.txt")" "$got"
  echo "INFO side effects of the app password on the copy: one audit row in oc_activity, oc_activity_mq and oc_notifications each (they stay), one oc_authtoken row (removed)"

  echo "# the tables again after the Collabora checks and the token removal: only the self-changing tables and oc_preferences may differ from the dump"
  db_hashes nextcloud >"$copy"
  bad=$(tables_bad "$scratch" "$copy")
  if [ "${VERIFY_WRITE:-0}" = 1 ]; then
    bad=$(tr ' ' '\n' <<<"$bad" | grep -v -x -F -f <(tr ' ' '\n' <<<"$WRITE_TABLES") | paste -sd' ' - || true)
    write_delta
  fi
  check "tables.equal-dump-after-office-checks" "" "${bad% }"

  local local_probe address_probe=error name_probe=error
  local_probe=$(probe_egress 127.0.0.1 80)
  check nextcloud.net.local-probe open "$local_probe"
  if [ "$local_probe" = open ]; then
    address_probe=$(probe_egress 1.1.1.1 443)
    name_probe=$(probe_egress example.com 443)
  fi
  check nextcloud.net.public-address-is-blocked closed "$address_probe"
  check nextcloud.net.public-name-is-blocked closed "$name_probe"

  check_office_egress

  echo "verify took $(($(now) - t0)) s"
  if [ "$FAILS" -gt 0 ]; then echo "RESULT: $FAILS check(s) FAILED"; exit 1; fi
  echo "RESULT: all checks passed"
}

case "${1:-}" in
  dump) source_dump cmd_dump "${2:-}" exited:nextcloud exited:nextcloud-cron exited:nextcloud-office "running:$SRC_PG" ;;
  restore) shift; cmd_restore "$@" ;;
  sample) shift; cmd_sample "$@" ;;
  verify) shift; source_verify cmd_verify "$@" ;;
  *) usage ;;
esac
