#!/usr/bin/env bash
# Immich migration (server, machine learning, PostgreSQL with VectorChord, Valkey).
# Dump from docker-host (read-only), restore into the cluster KUBECONFIG points at,
# seed the model cache, and verify the copy. Only the photo sample is dev-only.
#
#   MIGRATE_SOURCE_HOST=user@host immich.sh dump <dir>
#   immich.sh restore <dir>
#   MIGRATE_SOURCE_HOST=user@host immich.sh cache <dir>    # prod: after restore, before verify
#   MIGRATE_SOURCE_HOST=user@host immich.sh sample <dir>   # DEV ONLY; also seeds the cache
#   MIGRATE_SOURCE_HOST=user@host immich.sh verify <dir>
#
# What each step does
#   dump     reads the original (read-only: docker exec pg_dump and SELECT-only psql with
#            default_transaction_read_only=on, sudo find and sha256sum, one curl of
#            /api/server/version inside its container; no write, no temp file there).
#            The database is the state. The photos stay where they are (the export on
#            TrueNAS), so dump records only their list (size and path), not their content.
#   restore  recreates the copy's database from the dump (pg_restore --create, so the
#            database-level settings come with it) and empties the copy's job queues.
#   cache    replaces the copy's model cache from the original's Docker volume (read-only tar
#            stream) and checks the dump's hash list. Run while internet egress is still off.
#   sample   DEV ONLY: copies a few originals with their thumbnails, previews and encoded
#            videos, the profile images and the folder markers into the dev volume, then runs cache.
#   verify   compares the copy with the dump and with the original: every table by row hashes
#            (the dump restored into a scratch database in the copy's own server), database
#            facts, the database's paths against the export's file list, the volume and the
#            model cache, what the pods can reach, the OAuth redirect, the API as each user
#            (temporary API keys, removed again) and sampled files through the Gateway.
#
# Until cutover the copy runs the API worker only (IMMICH_WORKERS_INCLUDE=api) on a read-only
# photos mount: the job worker would write thumbnails, transcodes and backups into the dataset
# the original still owns.
# SOURCE_STOPPED=1: stop immich and immich-ml, do not remove them; keep
# immich-postgres running for dump and verify. Cache reads the stopped ML container's
# volume from the host and does not need PostgreSQL. Valkey is not read.
set -euo pipefail
umask 077

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
# shellcheck source-path=SCRIPTDIR
. "$HERE/lib.sh"

NS=immich
KS=immich
DEP=immich
ML=immich-ml
REDIS=immich-redis
PG_POD=immich-postgres-0
SAMPLE_NS=immich-sample
FQDN=immich.local.elmurphy.com
SRC_APP=immich
SRC_PG=immich-postgres
SRC_PHOTOS=/mnt/photos
SRC_MLCACHE=/var/lib/docker/volumes/immich-ml-cache/_data
DEV_PHOTOS_HOSTPATH=/var/lib/dev-volumes/immich-photos
# Where the app sees the photos; every path in the database starts with it.
UPLOAD=/usr/src/app/upload
# The folders the database points into. backups/ (the app's own nightly database dumps) is
# not referenced by any row and is left out of the list and of the sample.
MEDIA_DIRS="upload thumbs encoded-video profile library"
SAMPLE_MAX_MIB=${SAMPLE_MAX_MIB:-900}
# The owner the export squashes every client to; the app runs as it.
MEDIA_UID=1210
# Node 22 (global fetch and WebSocket) pinned by digest; it runs on the dev Docker network.
NODE_IMAGE=${NODE_IMAGE:-node@sha256:1314fb30ec37592d5845e5a160d522c0e680972aa534549940b8d73bde88481a}

usage() { die "usage: $0 dump <dir> | restore <dir> | cache <dir> | sample <dir> | verify <dir>"; }
kv() { awk -F= -v k="$1" '$1 == k { print substr($0, length(k) + 2) }' "$2"; }
now() { date +%s; }
sha() { shasum -a 256 | cut -c1-64; }
src_ssh_in() { ssh -o BatchMode=yes -o ConnectTimeout=8 "${MIGRATE_SOURCE_HOST:?set MIGRATE_SOURCE_HOST}" "$@"; }
# src_get <words>: src_run, retried once (SSH to docker-host times out now and then).
src_get() { src_run "$@" || { sleep 3; src_run "$@"; }; }
version_field() { jq -r '"\(.major).\(.minor).\(.patch)"' 2>/dev/null || echo unreadable; }

# ---------------------------------------------------------------- SQL shared by both ends
# Per table: "<table>|<rows>|<md5 over the sorted md5 of every row's text>". verify runs it on
# a scratch restore of the dump in the copy's own server, so the dump is compared with a
# render from the same binary as the copy (two builds can render the same value differently).
HASH_SQL=$(cat <<'SQL'
set timezone='UTC'; set datestyle='ISO, MDY'; set extra_float_digits=1; set bytea_output='hex'; set intervalstyle='postgres';
select format('select %L || ''|'' || count(*) || ''|'' || coalesce(md5(string_agg(h, '''' order by h)), ''-'') from (select md5(t::text) as h from %I.%I t) s', tablename, schemaname, tablename) from pg_tables where schemaname='public' order by tablename \gexec
SQL
)
FACTS_SQL=$(cat <<'SQL'
select 'fact.server_version|'||split_part(current_setting('server_version'),' ',1);
select 'fact.data_checksums|'||current_setting('data_checksums');
select 'fact.database|'||pg_encoding_to_char(encoding)||'|'||datcollate||'|'||datctype from pg_database where datname=current_database();
select 'fact.extensions_but_vector|'||string_agg(extname||' '||extversion, ',' order by extname) from pg_extension where extname<>'vector';
select 'fact.ext_vector|'||installed_version||'|'||default_version from pg_available_extensions where name='vector';
select 'fact.db_settings|'||coalesce((select string_agg(c, ' ; ' order by c) from pg_db_role_setting s join pg_database d on d.oid=s.setdatabase, unnest(s.setconfig) c where d.datname=current_database() and s.setrole=0),'');
select 'fact.tables|'||count(*) from pg_tables where schemaname='public';
select 'fact.indexes|'||count(*)||'|invalid='||count(*) filter (where not i.indisvalid) from pg_index i join pg_class c on c.oid=i.indexrelid join pg_namespace n on n.oid=c.relnamespace where n.nspname='public';
select 'fact.index_defs_md5|'||md5(string_agg(indexdef, E'\n' order by indexname)) from pg_indexes where schemaname='public';
select 'fact.functions|'||count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and not exists (select 1 from pg_depend d where d.objid=p.oid and d.deptype='e');
select 'fact.triggers|'||count(*) from pg_trigger t join pg_class c on c.oid=t.tgrelid join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and not t.tgisinternal;
select 'fact.owners_md5|'||md5(string_agg(c.relname||'|'||c.relkind::text||'|'||pg_get_userbyid(c.relowner)||'|'||coalesce(c.relacl::text,''), E'\n' order by c.relname, c.relkind)) from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public';
select 'fact.migrations|'||count(*)||'|'||md5(string_agg(name, ',' order by name)) from kysely_migrations;
SQL
)

# ---------------------------------------------------------------- dump
# Each attempt owns its snapshot connection. A failed consumer discards the snapshot
# before another attempt starts; never retry pg_dump against a previous snapshot.
dump_snapshot() (
  local dir=$1 n snap SNAP_PID=
  trap 'exec 8>&-; if [ -n "$SNAP_PID" ]; then kill "$SNAP_PID" 2>/dev/null || true; wait "$SNAP_PID" 2>/dev/null || true; fi' EXIT
  log "database: exporting a snapshot (read-only transaction held open over SSH)"
  rm -f "$WORK/in" "$WORK/out" "$WORK/err" || return 1
  mkfifo "$WORK/in" || return 1
  src_ssh_in "docker exec -i -e 'PGOPTIONS=-c default_transaction_read_only=on' $SRC_PG psql -U postgres -d immich -At -q -v ON_ERROR_STOP=1" <"$WORK/in" >"$WORK/out" 2>"$WORK/err" &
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
  src_run docker exec -e 'PGOPTIONS=-c default_transaction_read_only=on' "$SRC_PG" bash -o pipefail -c 'pg_dump "$@" | gzip -1' _ -U postgres -Fc --snapshot="$snap" immich 2>/dev/null |
    gzip -dc >"$WORK/immich.dump" || return 1
  [ -s "$WORK/immich.dump" ] || return 1
  log "per-table counts and row hashes, and facts, in the same snapshot"
  { echo "$HASH_SQL"; echo "$FACTS_SQL"; echo "select 'END';"; } >&8 || return 1
  for n in $(seq 1 600); do grep -q '^END$' "$WORK/out" && break; kill -0 "$SNAP_PID" 2>/dev/null || break; sleep 1; done
  grep -q '^END$' "$WORK/out" || return 1
  exec 8>&- || return 1
  if wait "$SNAP_PID"; then SNAP_PID=; else SNAP_PID=; return 1; fi
  grep -E '^[a-z_0-9]+\|[0-9]+\|[0-9a-f-]+$' "$WORK/out" | LC_ALL=C sort >"$dir/table-hashes.txt" || return 1
  grep -E '^fact\.' "$WORK/out" >"$dir/db-facts.txt" || return 1
  chmod 600 "$dir/table-hashes.txt" "$dir/db-facts.txt" || return 1
  log "database: $(wc -l <"$dir/table-hashes.txt" | tr -d ' ') tables hashed; facts:"
  cat "$dir/db-facts.txt"
  [ "$(wc -l <"$dir/table-hashes.txt" | tr -d ' ')" = "$(awk -F'|' '$1 == "fact.tables" { print $2 }' "$dir/db-facts.txt")" ] || return 1
  mv "$WORK/immich.dump" "$dir/immich.dump" || return 1
)

cmd_dump() {
  local dest=${1:-} dir t0 n tries artifact f version identity sessions owners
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
    local image
    # shellcheck disable=SC2016  # expanded by the source host shell
    image=$(src_framed sh -c 'docker inspect --format "$1" "$2" && printf "%s\n" .complete' _ '{{.Config.Image}}' "$SRC_APP") || die 'could not read the source image'
    version=$(source_image_tag "$image")
    version=${version#v}
  else
    log "version of the original (curl inside its container)"
    # shellcheck disable=SC2016  # expanded by the source host shell
    version=$(src_framed sh -c 'docker exec "$@" && printf "\n%s\n" .complete' _ \
      "$SRC_APP" curl -fsS http://localhost:2283/api/server/version | version_field) ||
      die 'could not read the source version'
  fi
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'invalid source version'
  printf '%s\n' "$version" >"$dir/version-source.txt"
  # shellcheck disable=SC2016  # expanded in the container
  identity=$(src_framed docker exec "$SRC_PG" sh -c 'printf "%s/%s\n%s\n" "$POSTGRES_USER" "$POSTGRES_DB" .complete') || die 'could not read the source database identity'
  [ "$identity" = postgres/immich ] ||
    die "the original's database user or name is not postgres/immich: restore assumes both"

  tries=$(src_tries)
  for ((n = 1; n <= tries; n++)); do
    if dump_snapshot "$dir"; then break; fi
    [ "$n" -lt "$tries" ] || die 'could not read a coherent source database snapshot'
    log "database: retrying with a fresh snapshot (attempt $((n + 1)))"
    sleep 2
  done

  # ---- the photos export: the list only (size and path); the content stays on the export
  log "photos export: list of files (size and path) under: $MEDIA_DIRS"
  # shellcheck disable=SC2016,SC2086  # expanded by the remote shell; MEDIA_DIRS is a word list
  src_capture "$WORK/photos.gz" sudo -n bash -o pipefail -c 'cd "$1" && shift && find "$@" -type f -printf "%s %p\n" | LC_ALL=C sort -k2 | gzip -1' _ "$SRC_PHOTOS" $MEDIA_DIRS || die 'could not read the photos export listing'
  gzip -dc "$WORK/photos.gz" >"$WORK/files.txt" || die 'incomplete photos export listing'
  [ -s "$WORK/files.txt" ] || die 'the file list is empty'
  mv "$WORK/files.txt" "$dir/files.txt"
  # shellcheck disable=SC2016,SC2086
  src_capture "$WORK/owners.gz" sudo -n bash -o pipefail -c 'cd "$1" && shift && find "$@" -printf "%y%m %U:%G\n" | sort | uniq -c | sort -rn | sed -n "1,6p" | gzip -1' _ "$SRC_PHOTOS" $MEDIA_DIRS || die 'could not read owners and modes on the export'
  owners=$(gzip -dc "$WORK/owners.gz") || die 'incomplete owners and modes on the export'
  [ -n "$owners" ] || die 'owners and modes on the export are empty'
  log "owner/mode groups on the export (up to six): $(wc -l <<<"$owners" | tr -d ' ')"

  # ---- model cache manifest (the models can be downloaded again; the copy has no internet)
  log "model cache: SHA-256 of every file"
  # shellcheck disable=SC2016
  src_capture "$WORK/models.gz" sudo -n bash -o pipefail -c 'cd "$1" && find . -type f -printf "%P\n" | LC_ALL=C sort | xargs -r -d "\n" sha256sum | gzip -1' _ "$SRC_MLCACHE" || die 'could not read the model-cache hash list'
  gzip -dc "$WORK/models.gz" >"$WORK/ml-cache.sha" || die 'incomplete model-cache hash list'
  [ -s "$WORK/ml-cache.sha" ] || die 'the source model-cache hash list is empty'
  mv "$WORK/ml-cache.sha" "$dir/ml-cache.sha"

  # shellcheck disable=SC2016  # expanded by the source host shell
  sessions=$(src_framed sh -c 'docker exec "$@" && printf "%s\n" .complete' _ \
    -e 'PGOPTIONS=-c default_transaction_read_only=on' "$SRC_PG" psql -U postgres -d immich -Atc "select count(*) from pg_stat_activity where state like 'idle in transaction%'") ||
    die 'could not count source database sessions'
  [[ "$sessions" =~ ^[0-9]+$ ]] || die 'invalid source database session count'
  log "source database sessions left by this dump: $sessions"
  {
    echo "dumped_at=$(date -u +%FT%TZ)"
    echo "version=$(cat "$dir/version-source.txt")"
    echo "dump.sha256=$(sha <"$dir/immich.dump")"
    echo "dump.bytes=$(wc -c <"$dir/immich.dump" | tr -d ' ')"
    echo "files.sha256=$(sha <"$dir/files.txt")"
    echo "files.count=$(wc -l <"$dir/files.txt" | tr -d ' ')"
    echo "files.bytes=$(awk '{ s += $1 } END { printf "%.0f", s }' "$dir/files.txt")"
    echo "ml-cache.sha256=$(sha <"$dir/ml-cache.sha")"
    echo "ml-cache.files=$(wc -l <"$dir/ml-cache.sha" | tr -d ' ')"
  } >"$rec"
  for f in files.count files.bytes ml-cache.files dump.bytes; do log "$f=$(kv "$f" "$rec")"; done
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
  log "resuming Flux and scaling $DEP to $RESTORE_REPLICAS"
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
  timeout 200 kubectl wait --for=delete pod -l "app.kubernetes.io/name=$DEP" -n "$NS" --timeout=180s >/dev/null
}

# pg_admin <db>: psql as the superuser inside the copy's Postgres; SQL on stdin.
pg_admin() { kubectl exec -i -n "$NS" "$PG_POD" -- psql -U postgres -d "${1:-postgres}" -At -q -v ON_ERROR_STOP=1; }
# pg_ro <db>: the same, in a read-only session.
pg_ro() { kubectl exec -i -n "$NS" "$PG_POD" -- env 'PGOPTIONS=-c default_transaction_read_only=on' psql -U postgres -d "$1" -At -q -v ON_ERROR_STOP=1; }

# facts_compare <dir>: the same facts as at dump time, taken from the copy.
facts_compare() {
  local dir=$1 line k want got
  pg_ro immich <<<"$FACTS_SQL" >"$WORK/facts-copy.txt"
  while IFS= read -r line; do
    k=${line%%|*}
    want=${line#*|}
    got=$(awk -F'|' -v k="$k" '$1 == k { print substr($0, length(k) + 2) }' "$WORK/facts-copy.txt")
    if [ "$k" = fact.ext_vector ]; then
      # pg_dump does not carry an extension's version: CREATE EXTENSION installs the image's
      # default. So the copy must be at the version the original's image offers (its default),
      # which is where ALTER EXTENSION UPDATE would take the original.
      check "fact.ext_vector.copy-installed-equals-source-image-default" "${want#*|}" "${got%%|*}"
      [ "${want%%|*}" = "${want#*|}" ] || echo "INFO the original's database has vector ${want%%|*} installed while its image offers ${want#*|}; the copy is created at ${got%%|*}"
      continue
    fi
    check "$k" "$want" "$got"
  done <"$dir/db-facts.txt"
}

cmd_restore() {
  local dir=${1:-} t0 t1 f
  for f in immich.dump db-facts.txt table-hashes.txt record.txt; do
    [ -f "$dir/$f" ] || die "no complete dump in $dir ($f is missing; run dump first)"
  done
  need kubectl shasum awk
  refuse_cutover_egress "$NS" restore
  FAILS=0
  RESTORE_WORK=$(mktemp -d)
  WORK=$RESTORE_WORK
  t0=$(now)
  trap restore_state EXIT
  check dump-sha256-equals-record "$(kv dump.sha256 "$dir/record.txt")" "$(sha <"$dir/immich.dump")"
  [ "$FAILS" = 0 ] || die "the dump file does not match its record"
  log "suspending Flux Kustomization $KS and stopping $DEP"
  stop_app

  log "database: dropping and recreating from the dump (pg_restore --create carries the database-level settings)"
  timeout 200 kubectl wait --for=condition=Ready "pod/$PG_POD" -n "$NS" --timeout=180s >/dev/null
  t1=$(now)
  echo 'drop database if exists immich with (force);' | pg_admin postgres >/dev/null
  if ! kubectl exec -i -n "$NS" "$PG_POD" -- pg_restore -U postgres -d postgres --create --exit-on-error <"$dir/immich.dump" >"$WORK/pgr.out" 2>"$WORK/pgr.err"; then
    log "pg_restore failed; its first error lines:"
    grep -m3 -E 'error|ERROR' "$WORK/pgr.err" | cut -c1-240 >&2 || true
    die "pg_restore failed"
  fi
  echo 'analyze;' | pg_admin immich >/dev/null
  log "database restored in $(($(now) - t1)) s (pg_restore stderr: $(wc -c <"$WORK/pgr.err" | tr -d ' ') bytes)"
  facts_compare "$dir"
  log "job queues: emptying the copy's Valkey (queues and cache of the previous copy)"
  check valkey-flushall OK "$(kubectl exec -n "$NS" "deploy/$REDIS" -- valkey-cli flushall | tr -d '\r')"
  if [ "$FAILS" -gt 0 ]; then die "restore: $FAILS check(s) FAILED"; fi
  log "restore finished in $(($(now) - t0)) s; $DEP starts when the trap scales it back up"
}

# ---------------------------------------------------------------- model cache (both clusters)
cmd_cache() {
  local dir=${1:-} f policies before after want got t0
  [ -n "$dir" ] || usage
  for f in ml-cache.sha record.txt; do
    [ -f "$dir/$f" ] || die "no complete dump in $dir ($f is missing; run dump first)"
  done
  need kubectl ssh shasum awk timeout
  source_validate_mode
  want=$(kv ml-cache.sha256 "$dir/record.txt")
  [ "$want" = "$(sha <"$dir/ml-cache.sha")" ] || die "the model-cache hash list does not match the dump record"
  # Fail closed if policies cannot be listed. Do not apply or remove an egress policy here.
  policies=$(timeout 60 kubectl get ciliumnetworkpolicy,networkpolicy -n "$NS" -o name) ||
    die "cannot list policies in $NS; refusing to seed the model cache"
  [[ "$policies" != *egress-internet* ]] || die "refusing to seed the model cache while an egress-internet policy is applied in $NS"
  timeout 200 kubectl rollout status "deploy/$ML" -n "$NS" --timeout=180s >/dev/null
  if [ "$SOURCE_STOPPED" = 1 ]; then
    before=$(source_guard "exited:$SRC_APP" "exited:$ML") || die "refusing cold model-cache seeding"
  fi

  t0=$(now)
  log "model cache: copying into the machine-learning volume (read-only sudo tar on the source)"
  timeout 120 kubectl exec -n "$NS" "deploy/$ML" -- find /cache -mindepth 1 -delete 2>/dev/null || die "could not empty the copy's model cache"
  # The archive holds the cache's entries, not "." itself: the volume's top directory belongs
  # to root and the pod (uid 1000) may not set its mode or time, which makes tar exit 2.
  # shellcheck disable=SC2016
  src_run sudo -n sh -c 'cd "$1" && find . -mindepth 1 -maxdepth 1 -printf "%P\0" | tar --null -T - -cf -' _ "$SRC_MLCACHE" 2>/dev/null |
    timeout 1800 kubectl exec -i -n "$NS" "deploy/$ML" -- tar -C /cache --no-same-owner -xf - 2>/dev/null || die "model-cache transfer failed; rerun cache before verify"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    after=$(source_guard "exited:$SRC_APP" "exited:$ML") || die "original container state changed during the cache transfer"
    [ "$before" = "$after" ] || die "original container state changed during the cache transfer"
  fi
  # shellcheck disable=SC2016
  got=$(timeout 300 kubectl exec -n "$NS" "deploy/$ML" -- sh -c 'cd /cache && find . -type f -printf "%P\n" | LC_ALL=C sort | xargs -d "\n" sha256sum' 2>/dev/null | sha) ||
    die "could not hash the copy's model cache"
  [ "$want" = "$got" ] || die "the model-cache hash list differs from the dump (if the original changed, run dump again)"
  log "model cache: hash list matches the dump ($(wc -l <"$dir/ml-cache.sha" | tr -d ' ') files); finished in $(($(now) - t0)) s"
}

# ---------------------------------------------------------------- sample (dev only)
SAMPLE_CLEAN=0
sample_cleanup() {
  trap - EXIT
  set +e
  if [ "$SAMPLE_CLEAN" = 1 ]; then
    timeout 180 kubectl delete namespace "$SAMPLE_NS" --ignore-not-found --wait=true >/dev/null 2>&1
  fi
  [ -z "$WORK" ] || rm -rf "$WORK"
}

# Which assets go into the sample: by a stable pseudo-random order (md5 of the id), a few of
# every image format, two live photos with their hidden videos, and three videos that have an
# encoded version. Prints "<asset id>|<class>".
SAMPLE_SQL=$(cat <<'SQL'
with img as (
  select a.id, lower(substring(a."originalPath" from '\.([^./]+)$')) ext,
         row_number() over (partition by lower(substring(a."originalPath" from '\.([^./]+)$')) order by md5(a.id::text)) rn
  from asset a join asset_exif e on e."assetId" = a.id
  where a.type = 'IMAGE' and a.visibility = 'timeline' and a."livePhotoVideoId" is null and a."deletedAt" is null
    and not a."isEdited" and e."fileSizeInByte" < 60000000
), live as (
  select a.id, a."livePhotoVideoId" vid from asset a
  where a."livePhotoVideoId" is not null and a."deletedAt" is null and not a."isEdited" order by md5(a.id::text) limit 2
), vid as (
  select a.id from asset a join asset_exif e on e."assetId" = a.id
  where a.type = 'VIDEO' and a.visibility = 'timeline' and a."deletedAt" is null and not a."isEdited"
    and e."fileSizeInByte" between 1000000 and 40000000
    and exists (select 1 from asset_file f where f."assetId" = a.id and f.type = 'encoded_video')
  order by md5(a.id::text) limit 3
)
select id || '|image-' || ext from img where rn <= case when ext = 'dng' then 2 else 5 end
union all select id || '|live-image' from live
union all select vid || '|live-video' from live
union all select id || '|video' from vid
order by 1;
SQL
)

# id_list <sample-ids file>: 'id','id',... for an SQL IN list (ids are UUIDs from the database).
id_list() { awk -F'|' '$1 ~ /^[0-9a-f-]{36}$/ { printf "%s'\''%s'\''", (n++ ? "," : ""), $1 }' "$1"; }

cmd_sample() {
  local dir=${1:-} image t0 n ids bytes
  for n in files.txt ml-cache.sha table-hashes.txt record.txt; do
    [ -f "$dir/$n" ] || die "no complete dump in $dir ($n is missing; run dump first)"
  done
  need kubectl ssh shasum awk
  kubectl get secret dev-ca -n cert-manager >/dev/null 2>&1 || die "refusing to run: this is not the dev cluster (no dev-ca secret)"
  FAILS=0
  WORK=$(mktemp -d)
  t0=$(now)
  trap sample_cleanup EXIT
  check copy-holds-the-dump.asset-rows "$(awk -F'|' '$1 == "asset" { print $2 }' "$dir/table-hashes.txt")" "$(pg_ro immich <<<'select count(*) from asset')"
  [ "$FAILS" = 0 ] || die "the copy's database is not a restore of this dump (run restore first)"

  log "choosing the sample from the copy's database"
  pg_ro immich <<<"$SAMPLE_SQL" >"$dir/sample-ids.txt"
  chmod 600 "$dir/sample-ids.txt"
  ids=$(id_list "$dir/sample-ids.txt")
  [ -n "$ids" ] || die "the sample is empty"
  log "sample classes: $(cut -d'|' -f2 "$dir/sample-ids.txt" | sort | uniq -c | awk '{ printf "%s=%s ", $2, $1 }')"
  {
    pg_ro immich <<EOF
select "originalPath" from asset where id in ($ids)
union select path from asset_file where "assetId" in ($ids)
union select "profileImagePath" from "user" where "profileImagePath" <> '';
EOF
  } | sed "s#^$UPLOAD/##" | LC_ALL=C sort -u >"$WORK/paths.txt"
  # the folder markers the app's start-up check reads (<folder>/.immich)
  # shellcheck disable=SC2016
  src_get sudo -n sh -c 'cd "$1" && find . -maxdepth 2 -name .immich -printf "%P\n"' _ "$SRC_PHOTOS" | LC_ALL=C sort >"$WORK/markers.txt"
  cat "$WORK/markers.txt" >>"$WORK/paths.txt"
  [ "$(grep -c -E '^/|(^|/)\.\.(/|$)' "$WORK/paths.txt" || true)" = 0 ] || die "a path in the sample is not under $UPLOAD"
  bytes=$(awk 'NR == FNR { want[$0] = 1; next } { p = substr($0, index($0, " ") + 1); if (p in want) s += $1 } END { printf "%.0f", s }' "$WORK/paths.txt" "$dir/files.txt")
  log "sample: $(wc -l <"$WORK/paths.txt" | tr -d ' ') files ($(wc -l <"$WORK/markers.txt" | tr -d ' ') markers), $((bytes / 1048576)) MiB by the dump's file list"
  [ "$((bytes / 1048576))" -le "$SAMPLE_MAX_MIB" ] || die "the sample is larger than SAMPLE_MAX_MIB=$SAMPLE_MAX_MIB"

  log "source hashes of the sample (read-only sudo sha256sum)"
  # shellcheck disable=SC2016
  src_ssh_in "sudo -n sh -c 'cd \"\$1\" && xargs -d \"\\n\" sha256sum' _ $SRC_PHOTOS 2>/dev/null" <"$WORK/paths.txt" | LC_ALL=C sort >"$dir/sample.sha"
  chmod 600 "$dir/sample.sha"
  check source-hashed-every-sample-file "$(wc -l <"$WORK/paths.txt" | tr -d ' ')" "$(wc -l <"$dir/sample.sha" | tr -d ' ')"
  [ "$FAILS" = 0 ] || die "the source did not return a hash for every file (a file may have been removed after the dump: run dump again)"

  image=$(kubectl get "deploy/$DEP" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')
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
  enableServiceLinks: false
  restartPolicy: Never
  containers:
    - name: tar
      image: $image
      command: [sleep, "7200"]
      volumeMounts:
        - {name: photos, mountPath: /dest}
  volumes:
    - name: photos
      hostPath:
        path: $DEV_PHOTOS_HOSTPATH
        type: DirectoryOrCreate
EOF
  timeout 260 kubectl wait --for=condition=Ready pod/sample -n "$SAMPLE_NS" --timeout=240s >/dev/null
  kubectl exec -n "$SAMPLE_NS" sample -- find /dest -mindepth 1 -delete
  log "copying the sample (read-only sudo tar on the source, streamed to the pod)"
  src_ssh_in "sudo -n tar -C $SRC_PHOTOS -T - -cf - 2>/dev/null" <"$WORK/paths.txt" | kubectl exec -i -n "$SAMPLE_NS" sample -- tar -C /dest -p --no-same-owner -xf -
  # every other top folder exists on the export too, even when empty
  # shellcheck disable=SC2086
  kubectl exec -n "$SAMPLE_NS" sample -- sh -c 'cd /dest && mkdir -p "$@"' _ $MEDIA_DIRS backups
  kubectl exec -n "$SAMPLE_NS" sample -- chown -R "$MEDIA_UID:$MEDIA_UID" /dest
  # shellcheck disable=SC2016
  kubectl exec -n "$SAMPLE_NS" sample -- sh -c 'cd /dest && find . -type f -printf "%P\n" | xargs -d "\n" sha256sum' | LC_ALL=C sort >"$WORK/vol.sha"
  check sample-hash-list-equals-source "$(sha <"$dir/sample.sha")" "$(sha <"$WORK/vol.sha")"
  check sample-file-count "$(wc -l <"$dir/sample.sha" | tr -d ' ')" "$(wc -l <"$WORK/vol.sha" | tr -d ' ')"

  cmd_cache "$dir"

  log "restarting $DEP so that its start-up folder check sees the sample"
  kubectl delete pod -n "$NS" -l "app.kubernetes.io/name=$DEP" --wait=true --timeout=120s >/dev/null
  timeout 330 kubectl rollout status "deploy/$DEP" -n "$NS" --timeout=300s >/dev/null
  if [ "$FAILS" -gt 0 ]; then
    echo "(a mismatch can mean the original changed a file after the dump: run dump again)"
    die "sample: $FAILS check(s) FAILED"
  fi
  log "sample finished in $(($(now) - t0)) s"
}

# ---------------------------------------------------------------- verify
SCRATCH_DB=immich_verify
KEY_NAME=migrate-verify
KEYS_MADE=0
remove_keys() { echo "delete from api_key where name like '$KEY_NAME-%'; select count(*) from api_key;" | pg_admin immich; }
verify_cleanup() {
  trap - EXIT
  set +e
  if [ "$KEYS_MADE" = 1 ]; then
    log "removing the temporary API keys"
    remove_keys >/dev/null 2>&1
  fi
  echo "drop database if exists $SCRATCH_DB with (force);" | pg_admin postgres >/dev/null 2>&1
  [ -z "$WORK" ] || rm -rf "$WORK"
}

# db_hashes <db>: "<table>|<rows>|<md5>" for every table, sorted, from the copy's own server.
db_hashes() { pg_ro "$1" <<<"$HASH_SQL" | { grep -E '^[a-z_0-9]+\|[0-9]+\|[0-9a-f-]+$' || true; } | LC_ALL=C sort; }
# tables_bad <a> <b>: the tables whose line differs between two hash lists.
tables_bad() { { LC_ALL=C comm -3 "$1" "$2" | tr -d '\t' | cut -d'|' -f1 | LC_ALL=C sort -u | paste -sd' ' -; } || true; }
# dq: one value from the scratch restore of the dump; SQL on stdin.
dq() { pg_ro "$SCRATCH_DB"; }
# sha_of <path> <sha256sum list>, size_of <path> <"size path" list>
sha_of() { awk -v p="$1" 'substr($0, 67) == p { print substr($0, 1, 64); exit }' "$2"; }
size_of() { awk -v p="$1" '{ i = index($0, " "); if (substr($0, i + 1) == p) { print $1; exit } }' "$2"; }
use_user() { cp "$WORK/hdr.$1" "$WORK/hdr"; }
gw_code() { gw_curl -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || true; }
gw_json() { # <jq filter> <curl args...>
  local f=$1
  shift
  { gw_curl "$@" 2>/dev/null | jq -r "$f" 2>/dev/null; } || true
}
# api_hash <curl args...>: "<http codes> <bytes> <first 16 of sha256>" of one or more responses
# streamed through the Gateway (the curl helper container cannot write to a host path).
HASH_PY=$(cat <<'PY'
import hashlib, sys
d = sys.stdin.buffer.read().split(b"\n__HTTP__")
body, codes = d[0], []
for p in d[1:]:
    codes.append(p[:3].decode("ascii", "replace"))
    body += p[3:]
print(",".join(codes) or "none", len(body), hashlib.sha256(body).hexdigest()[:16])
PY
)
api_hash() { { gw_curl -w '\n__HTTP__%{http_code}' "$@" 2>/dev/null || true; } | python3 -I -c "$HASH_PY"; }

gw_ping_wait() {
  local n
  for n in $(seq 1 60); do
    [ "$(gw_code "https://$FQDN/api/server/ping")" = 200 ] && return 0
    sleep 5
  done
  die "the Gateway never answered /api/server/ping with 200"
}
mem_summary() {
  kubectl get --raw "/api/v1/nodes/$(kubectl get pod -n "$NS" -l "app.kubernetes.io/name=$DEP" -o jsonpath='{.items[0].spec.nodeName}')/proxy/stats/summary" |
    jq -r --arg ns "$NS" '[.pods[] | select(.podRef.namespace == $ns) | "\(.podRef.name | sub("-[0-9a-f]{8,10}-[a-z0-9]{5}$"; "")): \(.memory.workingSetBytes / 1048576 | floor)"] | join(", ")'
}

# Connection probes from the workloads' own runtimes (Node in the server, Python in machine learning).
TCP_JS='const n=require("net");const [h,p]=process.argv.slice(1);const s=n.connect({host:h,port:+p,timeout:4000});s.on("connect",()=>{console.log("open");s.destroy()});s.on("timeout",()=>{console.log("timeout");s.destroy()});s.on("error",e=>console.log("error:"+e.code))'
DNS_JS='require("dns").lookup(process.argv[1],{family:4},(e,a)=>console.log(e?"unresolved":a))'
TCP_PY=$(cat <<'PY'
import socket, sys
s = socket.socket()
s.settimeout(4)
try:
    s.connect((sys.argv[1], int(sys.argv[2])))
    print("open")
except socket.timeout:
    print("timeout")
except OSError:
    print("error")
PY
)
app_tcp() { { kubectl exec -n "$NS" "deploy/$DEP" -- node -e "$TCP_JS" "$1" "$2" 2>/dev/null | head -1; } || true; }
ml_tcp() { { kubectl exec -n "$NS" "deploy/$ML" -- python3 -c "$TCP_PY" "$1" "$2" 2>/dev/null | head -1; } || true; }
app_http() { kubectl exec -n "$NS" "deploy/$DEP" -- curl -sk -m 8 -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || true; }

# people_sql <user id>: the people the server lists for a user (its getAllForUser query without
# partners and albums shared by others): owned people that have a name or enough visible faces.
people_sql() {
  cat <<EOF
with faces as (
  select af."personGroupId" g, count(*) c from asset_face af
  where af."deletedAt" is null and af."isVisible" is true and af."assetVisibility" = 'timeline' and af."assetDeletedAt" is null
    and af."ownerId" = '$1' and af."personGroupId" in (select "personGroupId" from person where "ownerId" = '$1')
  group by 1)
select count(*) from person p join faces f on f.g = p."personGroupId"
where p."ownerId" = '$1' and (p.name <> '' or f.c >= coalesce((select (value -> 'people' ->> 'minimumFaces')::int from user_metadata where "userId" = '$1' and key = 'preferences'), 3));
EOF
}

cmd_verify() {
  local dir=${1:-} t0 f n want got out scratch copy uid adm label key ids id own orig thumb prev enc class size mid vs oauth issuer cid oip users
  for f in immich.dump db-facts.txt table-hashes.txt files.txt ml-cache.sha record.txt version-source.txt; do
    [ -f "$dir/$f" ] || die "no complete dump in $dir ($f is missing; run dump first)"
  done
  need kubectl ssh jq shasum openssl python3 awk
  FAILS=0
  t0=$(now)
  gw_setup "$FQDN"
  trap verify_cleanup EXIT
  umask 077

  echo "# the dump against its record"
  check dump-sha256-equals-record "$(kv dump.sha256 "$dir/record.txt")" "$(sha <"$dir/immich.dump")"
  check files-list-sha256-equals-record "$(kv files.sha256 "$dir/record.txt")" "$(sha <"$dir/files.txt")"

  echo "# readiness: rollouts, then the ping path through the Gateway (503 until the pod is ready)"
  timeout 330 kubectl rollout status "deploy/$DEP" -n "$NS" --timeout=300s >/dev/null || die "the app is not rolled out"
  timeout 200 kubectl rollout status "deploy/$ML" -n "$NS" --timeout=180s >/dev/null || die "machine learning is not rolled out"
  # rollout status is content with zero replicas, and the checks below exec into every workload
  got=
  for f in "deploy/$DEP" "deploy/$ML" "deploy/$REDIS" statefulset/immich-postgres; do
    got="$got$(kubectl get "$f" -n "$NS" -o jsonpath='{.status.readyReplicas}')/"
  done
  check workloads.ready-replicas "1/1/1/1/" "$got"
  if [ "$FAILS" -gt 0 ]; then echo "RESULT: $FAILS check(s) FAILED (a workload is not running; nothing else was checked)"; exit 1; fi
  gw_ping_wait
  echo "flux Kustomization $KS spec.suspend=$(kubectl get ks "$KS" -n flux-system -o jsonpath='{.spec.suspend}')"
  check namespace.pod-security-enforce restricted "$(kubectl get ns "$NS" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')"
  check route.accepted-at-current-generation "True True yes" "$(kubectl get httproute immich -n "$NS" -o json | jq -r '. as $r | .status.parents[0].conditions as $c | "\($c[] | select(.type == "Accepted") | .status) \($c[] | select(.type == "ResolvedRefs") | .status) \(if ([$c[].observedGeneration] | min) == $r.metadata.generation then "yes" else "no" end)"')"
  want=$(grep -oE 'sha256:[0-9a-f]{64}' "$HERE/../../docker/immich/compose.yml" | cut -c8-19 | LC_ALL=C sort | paste -sd' ' -)
  got=$(kubectl get deploy,statefulset -n "$NS" -o jsonpath='{range .items[*]}{.spec.template.spec.containers[0].image}{"\n"}{end}' | grep -oE 'sha256:[0-9a-f]{64}' | cut -c8-19 | LC_ALL=C sort | paste -sd' ' -)
  check images.digests-equal-compose "$want" "$got"
  echo "INFO before cutover: IMMICH_WORKERS_INCLUDE=$(kubectl get "deploy/$DEP" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="IMMICH_WORKERS_INCLUDE")].value}') (no job worker), photos mount readOnly=$(kubectl get "deploy/$DEP" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].volumeMounts[?(@.name=="photos")].readOnly}')"

  echo "# version: original (curl inside its container) against the dump and the copy (through the Gateway)"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    source_check_exited "$SRC_APP" immich-ml
    vs=$(source_image_tag "$(source_image "$SRC_APP")")
    check version.original-image-vs-dump "$(cat "$dir/version-source.txt")" "${vs#v}"
    check version.copy-vs-dump "$(cat "$dir/version-source.txt")" "$(gw_curl "https://$FQDN/api/server/version" | version_field)"
  else
    vs=$(src_get docker exec "$SRC_APP" curl -fsS http://localhost:2283/api/server/version | version_field)
    check version.original-now-vs-dump "$(cat "$dir/version-source.txt")" "$vs"
    check version.copy-vs-original "$vs" "$(gw_curl "https://$FQDN/api/server/version" | version_field)"
  fi

  echo "# database: the dump is restored (tables and rows, no indexes) into a scratch database in the copy's own server and rendered by the same binary as the copy"
  printf 'set client_min_messages = warning;\ndrop database if exists %s with (force);\ncreate database %s template template0;\n' "$SCRATCH_DB" "$SCRATCH_DB" | pg_admin postgres >/dev/null
  kubectl exec -i -n "$NS" "$PG_POD" -- pg_restore -U postgres -d "$SCRATCH_DB" --section=pre-data --section=data --exit-on-error <"$dir/immich.dump" >/dev/null 2>&1 || die "scratch restore failed"
  scratch="$WORK/scratch.txt"
  copy="$WORK/copy.txt"
  db_hashes "$SCRATCH_DB" >"$scratch"
  db_hashes immich >"$copy"
  check tables.count "$(awk -F'|' '$1 == "fact.tables" { print $2 }' "$dir/db-facts.txt")" "$(wc -l <"$copy" | tr -d ' ')"
  check tables.dump-file-equals-source-snapshot "" "$(tables_bad "$dir/table-hashes.txt" "$scratch")"
  check tables.copy-equals-dump "" "$(tables_bad "$scratch" "$copy")"
  echo "INFO rows: $(awk -F'|' '$1 ~ /^(asset|asset_exif|asset_file|asset_face|person|album|user|smart_search|face_search|memory|session|api_key)$/ { printf "%s=%s ", $1, $2 }' "$copy")"
  facts_compare "$dir"

  echo "# persistence: the state must sit on its claim, not on a per-container volume of the image"
  check persistence.database-directory-is-on-its-claim yes "$(on_claim "$NS" "$PG_POD" "$(pg_ro immich <<<'show data_directory')" "data-$PG_POD")"
  check persistence.model-cache-is-on-its-claim yes "$(on_claim "$NS" "deploy/$ML" /cache ml-cache)"

  echo "# the database against the export's file list taken at dump time (paths and sizes; counts only)"
  dq <<'EOF' | sed "s#^$UPLOAD/##" | LC_ALL=C sort -u >"$WORK/db-paths.txt"
select "originalPath" from asset union all select path from asset_file
union all select "profileImagePath" from "user" where "profileImagePath" <> ''
union all select "thumbnailPath" from person where "thumbnailPath" <> '';
EOF
  cut -d' ' -f2- "$dir/files.txt" | LC_ALL=C sort -u >"$WORK/export-paths.txt"
  check export.database-paths-not-on-export 0 "$(LC_ALL=C comm -23 "$WORK/db-paths.txt" "$WORK/export-paths.txt" | wc -l | tr -d ' ')"
  dq <<<'select a."originalPath" || '"'|'"' || e."fileSizeInByte" from asset a join asset_exif e on e."assetId" = a.id' | sed "s#^$UPLOAD/##" | LC_ALL=C sort >"$WORK/db-sizes.txt"
  awk '{ i = index($0, " "); print substr($0, i + 1) "|" $1 }' "$dir/files.txt" | LC_ALL=C sort >"$WORK/export-sizes.txt"
  check export.originals-with-the-recorded-size "$(awk -F'|' '$1 == "asset" { print $2 }' "$scratch")" "$(LC_ALL=C comm -12 "$WORK/db-sizes.txt" "$WORK/export-sizes.txt" | wc -l | tr -d ' ')"
  echo "INFO files on the export that no row points at: $(LC_ALL=C comm -13 "$WORK/db-paths.txt" "$WORK/export-paths.txt" | awk -F/ '{ n = $NF; if (n == ".immich") c = "folder-marker"; else if (n ~ /^\.nfs/) c = "nfs-silly-rename"; else c = "other"; k[c]++ } END { for (c in k) printf "%s=%s ", c, k[c] }')"

  echo "# the photos volume and the model cache in the copy"
  if [ -f "$dir/sample.sha" ] && [ "$MODE" = dev ]; then
    # shellcheck disable=SC2016
    kubectl exec -n "$NS" "deploy/$DEP" -- sh -c 'cd "$1" && find . -type f -printf "%P\n" | xargs -d "\n" sha256sum' _ "$UPLOAD" | LC_ALL=C sort >"$WORK/vol.sha"
    check "volume.hash-list-equals-sample($(wc -l <"$dir/sample.sha" | tr -d ' ') files)" "$(sha <"$dir/sample.sha")" "$(sha <"$WORK/vol.sha")"
  else
    # the whole export is mounted: every path the database points at must be there
    # shellcheck disable=SC2016,SC2086
    kubectl exec -n "$NS" "deploy/$DEP" -- sh -c 'cd "$1" && shift && find "$@" -type f' _ "$UPLOAD" $MEDIA_DIRS | LC_ALL=C sort -u >"$WORK/vol-paths.txt"
    check volume.database-paths-not-in-the-mount 0 "$(LC_ALL=C comm -23 "$WORK/db-paths.txt" "$WORK/vol-paths.txt" | wc -l | tr -d ' ')"
  fi
  # shellcheck disable=SC2016
  kubectl exec -n "$NS" "deploy/$ML" -- sh -c 'cd /cache && find . -type f -printf "%P\n" | LC_ALL=C sort | xargs -d "\n" sha256sum' | LC_ALL=C sort >"$WORK/ml.sha"
  check "ml-cache.dumped-files-missing-or-different($(wc -l <"$dir/ml-cache.sha" | tr -d ' ') files)" 0 "$(LC_ALL=C sort "$dir/ml-cache.sha" | LC_ALL=C comm -23 - "$WORK/ml.sha" | wc -l | tr -d ' ')"
  echo "INFO model-cache files the copy added: $(LC_ALL=C sort "$dir/ml-cache.sha" | LC_ALL=C comm -13 - "$WORK/ml.sha" | wc -l | tr -d ' ')"

  echo "# what the pods can reach (probes from the workloads' own runtimes)"
  check net.app-to-postgres open "$(app_tcp immich-postgres 5432)"
  check net.app-to-valkey open "$(app_tcp immich-redis 6379)"
  check net.app-to-ml-ping pong "$(kubectl exec -n "$NS" "deploy/$DEP" -- curl -s -m 8 http://immich-ml:3003/ping 2>/dev/null || true)"
  check net.app-to-internet timeout "$(app_tcp 1.1.1.1 443)"
  check net.ml-to-postgres timeout "$(ml_tcp immich-postgres 5432)"
  check net.ml-to-internet timeout "$(ml_tcp 1.1.1.1 443)"
  oip=$(kubectl exec -n "$NS" "deploy/$DEP" -- node -e "$DNS_JS" "$FQDN" 2>/dev/null || true)
  if [ -n "$oip" ] && [ "$oip" != unresolved ] && [ "$oip" != "$GW_IP" ]; then
    check net.app-to-the-original-by-its-dns-address timeout "$(app_tcp "$oip" 443)"
  else
    echo "INFO $FQDN resolves to the Gateway or not at all from the pod: no original to stay away from"
  fi
  check net.app-to-a-route-its-policy-does-not-allow-through-the-gateway 403 "$(app_http --resolve "$FQDN:443:$GW_IP" "https://$FQDN/api/server/ping")"

  echo "# login: OAuth is the stored method; the server reaches the issuer by its public name through the Gateway"
  oauth=$(dq <<<"select coalesce(value #>> '{oauth,enabled}', 'false') || ' ' || coalesce(value #>> '{passwordLogin,enabled}', 'true') from system_metadata where key = 'system-config'")
  check features.oauth-and-password-login-as-in-dump "${oauth:-false true}" "$(gw_json '"\(.oauth) \(.passwordLogin)"' "https://$FQDN/api/server/features")"
  check config.initialized-onboarded-not-in-maintenance "true true false" "$(gw_json '"\(.isInitialized) \(.isOnboarded) \(.maintenanceMode)"' "https://$FQDN/api/server/config")"
  if [ "${oauth%% *}" = true ]; then
    issuer=$(dq <<<"select split_part(value #>> '{oauth,issuerUrl}', '/', 3) from system_metadata where key = 'system-config'")
    cid=$(dq <<<"select value #>> '{oauth,clientId}' from system_metadata where key = 'system-config'")
    check oauth.issuer-discovery-from-the-pod 200 "$(app_http "https://$issuer/.well-known/openid-configuration")"
    out=$(gw_curl -X POST -H 'content-type: application/json' -d "{\"redirectUri\":\"https://$FQDN/auth/login\"}" -w '\n%{http_code}' "https://$FQDN/api/oauth/authorize" 2>/dev/null || true)
    got=$(sed '$d' <<<"$out" | jq -r '.url // ""' 2>/dev/null || true)
    check oauth.authorize-redirects-to-the-issuer-with-the-stored-client "201 $issuer yes" "$(tail -1 <<<"$out") $(sed -E 's#^https?://([^/]+).*#\1#' <<<"$got") $([ -n "$cid" ] && [ "$(sed -nE 's/.*[?&]client_id=([^&]+).*/\1/p' <<<"$got")" = "$cid" ] && echo yes || echo no)"
    out=
    got=
    cid=
  else
    echo "INFO OAuth is not enabled in the dump: no issuer checks"
  fi

  echo "# API through the Gateway with one temporary API key per user (rows in the copy's database, removed at the end)"
  check api.no-key 401 "$(gw_code "https://$FQDN/api/server/statistics")"
  users="$WORK/users.txt"
  dq <<<'select id || '"'|'"' || "isAdmin" from "user" where "deletedAt" is null order by id' >"$users"
  KEYS_MADE=1
  n=0
  while IFS='|' read -r uid adm <&3; do
    n=$((n + 1))
    key=$(openssl rand -hex 32)
    printf 'x-api-key: %s\n' "$key" >"$WORK/hdr.$n"
    echo "insert into api_key (name, key, \"userId\", permissions) values ('$KEY_NAME-$n', decode('$(printf %s "$key" | shasum -a 256 | cut -c1-64)', 'hex'), '$uid', '{all}');" | pg_admin immich >/dev/null 2>&1 || true
    key=
  done 3<"$users"
  got=$(pg_ro immich <<<"select count(*) from api_key where name like '$KEY_NAME-%'")
  check api.users-with-a-key "$(awk -F'|' '$1 == "user" { print $2 }' "$scratch")" "$got"
  if [ "$got" != "$n" ] || [ "$n" = 0 ]; then
    echo "RESULT: $FAILS check(s) FAILED (the copy does not hold the dump's users, so no API key could be made; the API and file checks were not run)"
    exit 1
  fi

  n=0
  while IFS='|' read -r uid adm <&3; do
    n=$((n + 1))
    use_user "$n"
    label="user$n($([ "$adm" = true ] && echo admin || echo member))"
    check "api.$label.me" "yes $adm" "$(gw_json '"\(.id) \(.isAdmin)"' "https://$FQDN/api/users/me" | sed "s/^$uid /yes /")"
    want=$(dq <<<"select count(*) filter (where type = 'IMAGE') || ' ' || count(*) filter (where type = 'VIDEO') || ' ' || count(*) from asset where \"ownerId\" = '$uid' and visibility in ('archive', 'timeline') and \"deletedAt\" is null")
    check "api.$label.asset-statistics" "$want" "$(gw_json '"\(.images) \(.videos) \(.total)"' "https://$FQDN/api/assets/statistics")"
    want=$(dq <<<"select count(*) from asset where \"ownerId\" = '$uid' and visibility = 'timeline' and \"deletedAt\" is null")
    check "api.$label.timeline-buckets-sum" "$want" "$(gw_json 'map(.count) | add // 0' "https://$FQDN/api/timeline/buckets?visibility=timeline")"
    want=$(dq <<<"select count(*) from asset where \"ownerId\" = '$uid' and \"deletedAt\" is null")
    check "api.$label.search-statistics" "$want" "$(gw_json '.total' -X POST -H 'content-type: application/json' -d '{}' "https://$FQDN/api/search/statistics")"
    want=$(dq <<<"select count(*) from album_user au join album a on a.id = au.\"albumId\" where au.\"userId\" = '$uid' and a.\"deletedAt\" is null")
    check "api.$label.albums" "$want" "$(gw_json 'length' "https://$FQDN/api/albums")"
    want=$(people_sql "$uid" | dq)
    check "api.$label.people" "$want" "$(gw_json '.total' "https://$FQDN/api/people?withHidden=true")"
    want=$(dq <<<"select count(*) from memory where \"ownerId\" = '$uid' and \"deletedAt\" is null")
    check "api.$label.memories" "$want" "$(gw_json 'length' "https://$FQDN/api/memories")"
    want=$(dq <<<"select count(*) from tag where \"userId\" = '$uid'")
    check "api.$label.tags" "$want" "$(gw_json 'length' "https://$FQDN/api/tags")"
    # smart search: the text model from the carried cache (no internet) and the restored vector index
    out=$(GW_MAX_TIME=120 gw_curl -X POST -H 'content-type: application/json' -d '{"query":"beach","size":5}' "https://$FQDN/api/search/smart" 2>/dev/null || true)
    ids=$(jq -r '[.assets.items[].id] | map("'"'"'" + . + "'"'"'") | join(",")' <<<"$out" 2>/dev/null || true)
    want=$(dq <<<"select least(5, count(*)) from smart_search s join asset a on a.id = s.\"assetId\" where a.\"ownerId\" = '$uid' and a.visibility = 'timeline' and a.\"deletedAt\" is null")
    got=$(GW_MAX_TIME=120 gw_json '[.assets.items[].id] | map("'"'"'" + . + "'"'"'") | join(",")' -X POST -H 'content-type: application/json' -d '{"query":"beach","size":5}' "https://$FQDN/api/search/smart")
    check "api.$label.smart-search(results, owned by the user, same twice)" "$want $want yes" "$(jq -r '.assets.items | length' <<<"$out" 2>/dev/null || echo 0) $([ -n "$ids" ] && dq <<<"select count(*) from asset where \"ownerId\" = '$uid' and id in ($ids)" || echo 0) $([ -n "$ids" ] && [ "$ids" = "$got" ] && echo yes || echo no)"
    out=
    if [ "$adm" = true ]; then
      want=$(dq <<<"select count(*) filter (where a.type = 'IMAGE' and a.visibility <> 'hidden') || ' ' || count(*) filter (where a.type = 'VIDEO' and a.visibility <> 'hidden') || ' ' || coalesce(sum(e.\"fileSizeInByte\") filter (where a.\"libraryId\" is null), 0) || ' ' || coalesce(sum(e.\"fileSizeInByte\") filter (where a.\"libraryId\" is null and a.type = 'IMAGE'), 0) || ' ' || coalesce(sum(e.\"fileSizeInByte\") filter (where a.\"libraryId\" is null and a.type = 'VIDEO'), 0) || ' ' || count(distinct u.id) from \"user\" u left join asset a on a.\"ownerId\" = u.id and a.\"deletedAt\" is null left join asset_exif e on e.\"assetId\" = a.id")
      check "api.$label.server-statistics" "$want" "$(gw_json '"\(.photos) \(.videos) \(.usage) \(.usagePhotos) \(.usageVideos) \(.usageByUser | length)"' "https://$FQDN/api/server/statistics")"
      echo "INFO job queues (no worker before cutover): $(gw_json '"queues=\(length) active=\([.[].statistics.active] | add) waiting=\([.[].statistics.waiting] | add) failed=\([.[].statistics.failed] | add) paused=\([.[] | select(.isPaused)] | length)"' "https://$FQDN/api/queues")"
      got=$({ GW_MAX_TIME=5 gw_curl -i --http1.1 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "https://$FQDN/api/socket.io/?EIO=4&transport=websocket" 2>/dev/null | head -1 | tr -d '\r'; } || true)
      check "api.$label.websocket-upgrade" "HTTP/1.1 101 Switching Protocols" "$got"
    else
      check "api.$label.server-statistics-is-admin-only" 403 "$(gw_code "https://$FQDN/api/server/statistics")"
    fi
  done 3<"$users"

  if [ -f "$dir/sample-ids.txt" ] && [ -f "$dir/sample.sha" ]; then
    echo "# files through the Gateway: one sampled asset of every class, as its owner. Originals against the original's file now (read-only sudo sha256sum), derived files against the hashes taken at sample time"
    awk -F'|' '!seen[$2]++' "$dir/sample-ids.txt" >"$WORK/picks.txt"
    # ids and paths come from the dump (the scratch restore), not from the copy under test
    dq <<EOF | sed "s#$UPLOAD/##g" >"$WORK/pick-rows.txt"
select a.id || '|' || a."ownerId" || '|' || a."originalPath"
  || '|' || coalesce((select path from asset_file f where f."assetId" = a.id and f.type = 'thumbnail' and not f."isEdited" limit 1), '')
  || '|' || coalesce((select path from asset_file f where f."assetId" = a.id and f.type = 'preview' and not f."isEdited" limit 1), '')
  || '|' || coalesce((select path from asset_file f where f."assetId" = a.id and f.type = 'encoded_video' limit 1), '')
from asset a where a.id in ($(id_list "$WORK/picks.txt")) order by a.id;
EOF
    cut -d'|' -f3 "$WORK/pick-rows.txt" >"$WORK/orig.txt"
    # shellcheck disable=SC2016
    src_ssh_in "sudo -n sh -c 'cd \"\$1\" && xargs -d \"\\n\" sha256sum' _ $SRC_PHOTOS 2>/dev/null" <"$WORK/orig.txt" >"$WORK/src-now.sha" || true
    n=0
    while IFS='|' read -r id own orig thumb prev enc <&3; do
      n=$((n + 1))
      class=$(awk -F'|' -v i="$id" '$1 == i { print $2 }' "$WORK/picks.txt")
      use_user "$(awk -F'|' -v u="$own" '$1 == u { print NR }' "$users")"
      want=$(sha_of "$orig" "$WORK/src-now.sha")
      check "file.$class.original" "200 $(size_of "$orig" "$dir/files.txt") ${want:0:16}" "$(GW_MAX_TIME=180 api_hash "https://$FQDN/api/assets/$id/original")"
      if [ -n "$thumb" ]; then
        want=$(sha_of "$thumb" "$dir/sample.sha")
        check "file.$class.thumbnail" "200 $(size_of "$thumb" "$dir/files.txt") ${want:0:16}" "$(api_hash "https://$FQDN/api/assets/$id/thumbnail?size=thumbnail")"
      fi
      if [ -n "$prev" ]; then
        want=$(sha_of "$prev" "$dir/sample.sha")
        check "file.$class.preview" "200 $(size_of "$prev" "$dir/files.txt") ${want:0:16}" "$(api_hash "https://$FQDN/api/assets/$id/thumbnail?size=preview")"
      fi
      if [ -n "$enc" ]; then
        want=$(sha_of "$enc" "$dir/sample.sha")
        size=$(size_of "$enc" "$dir/files.txt")
        mid=$((size / 2))
        got=$({ gw_curl -H "Range: bytes=0-$((mid - 1))" -w '\n__HTTP__%{http_code}' "https://$FQDN/api/assets/$id/video/playback" 2>/dev/null || true; GW_MAX_TIME=180 gw_curl -H "Range: bytes=$mid-" -w '\n__HTTP__%{http_code}' "https://$FQDN/api/assets/$id/video/playback" 2>/dev/null || true; } | python3 -I -c "$HASH_PY")
        check "file.$class.playback-in-two-ranges" "206,206 $size ${want:0:16}" "$got"
      fi
    done 3<"$WORK/pick-rows.txt"
    check file.classes-checked "$(wc -l <"$WORK/picks.txt" | tr -d ' ')" "$n"
    n=0
    while IFS='|' read -r uid adm <&3; do
      n=$((n + 1))
      id=$(awk -F'|' -v u="$uid" '$2 != u { print $1; exit }' "$WORK/pick-rows.txt")
      [ -n "$id" ] || continue
      use_user "$n"
      check "file.user$n.another-users-original" 404 "$(gw_code "https://$FQDN/api/assets/$id/original")"
    done 3<"$users"
    rm -f "$WORK/hdr"
    check file.original-without-a-key 401 "$(gw_code "https://$FQDN/api/assets/$(head -1 "$WORK/pick-rows.txt" | cut -d'|' -f1)/original")"
  else
    echo 'INFO no complete sample: skipped Gateway checks for asset originals, thumbnails, previews, ranged video playback, sample-class coverage, cross-user access and unauthenticated original access'
  fi
  rm -f "$WORK"/hdr "$WORK"/hdr.* "$WORK"/*.txt "$WORK"/*.sha
  echo "INFO working set during verify (MiB, kubelet summary API): $(mem_summary)"

  echo "# the temporary API keys are removed again, and the tables still equal the dump"
  got=$(remove_keys | tail -1)
  KEYS_MADE=0
  check api-key-count-back-to-dump "$(awk -F'|' '$1 == "api_key" { print $2 }' "$dir/table-hashes.txt")" "$got"
  db_hashes "$SCRATCH_DB" >"$scratch"
  db_hashes immich >"$copy"
  check tables.copy-equals-dump-after-the-api-checks "" "$(tables_bad "$scratch" "$copy")"

  echo "verify took $(($(now) - t0)) s"
  if [ "$FAILS" -gt 0 ]; then echo "RESULT: $FAILS check(s) FAILED"; exit 1; fi
  echo "RESULT: all checks passed"
}

case "${1:-}" in
  dump) source_dump cmd_dump "${2:-}" "exited:$SRC_APP" exited:immich-ml "running:$SRC_PG" ;;
  restore) shift; cmd_restore "$@" ;;
  cache) shift; cmd_cache "$@" ;;
  sample) shift; cmd_sample "$@" ;;
  verify) shift; source_verify cmd_verify "$@" ;;
  *) usage ;;
esac
