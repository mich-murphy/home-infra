#!/usr/bin/env bash
# Pinchflat migration (Compose project `pinchflat`, namespace `pinchflat`).
# Dump from docker-host (read-only), restore into the cluster KUBECONFIG points at, create the
# dev stand-in for the downloads folder, and verify the copy.
#
#   MIGRATE_SOURCE_HOST=user@host pinchflat.sh dump <dir>
#   pinchflat.sh restore <dir>                               # HOLD_JOBS=1 (default) or 0
#   MIGRATE_SOURCE_HOST=user@host pinchflat.sh sample <dir>  # DEV ONLY
#   MIGRATE_SOURCE_HOST=user@host pinchflat.sh verify <dir>  # HOLD_JOBS as given to restore
#
# What is carried from the config volume (and why): db/pinchflat.db with its -wal (sources,
# media items, media profiles, settings, the job queue), metadata/ (the per-item metadata and
# thumbnails the database points at; the copy has no internet to fetch them again) and extras/
# (cookies, yt-dlp configuration, the user script, time zone data).
# Not carried, recorded as counts in not-carried.txt: logs/ (the original's history) and what
# the original keeps in its container layer (yt-dlp output under /tmp, the yt-dlp binary it
# updated in place).
#
# Dump method: the database is in WAL mode, so the database and its -wal are read together in
# one `sudo tar` stream (https://www.sqlite.org/wal.html). A copy taken while a writer is
# active may be inconsistent (https://www.sqlite.org/howtocorrupt.html), so dump records size,
# mtime and SHA-256 of both files before and after the stream and retries until they are
# identical, then runs PRAGMA integrity_check on a laptop copy. The other files are a second
# stream, accepted when the hashes of the tar's members equal a hash list taken on the source
# after it. Nothing is written on docker-host and nothing is stopped.
#
# The hold (HOLD_JOBS=1, the default, until cutover). Pinchflat has no switch for its
# scheduled work, and a copy without internet and with a read-only /downloads still changes
# its own database. Measured on a network-less copy of the dumped database:
#   - the nightly retention worker cleared the file paths of the items past their source's
#     retention period (and set prevent_download), although it could not delete the files;
#   - the nightly quality-upgrade worker queued downloads that failed, retried and wrote
#     last_error on the items;
#   - the scheduled indexing jobs ran, failed and retried (184 yt-dlp calls in 150 s).
# restore therefore clears sources.retention_period_days and
# media_profiles.redownload_delay_days and marks every unfinished job cancelled, on the copy
# only. With the three in place nothing changed in any table over the same test. At cutover,
# restore a fresh dump with HOLD_JOBS=0 (the database unchanged) and verify with HOLD_JOBS=0.
#
# verify compares the copy with the dump and with the original: the dump files against their
# record, the image, every table by count and row hash (the copy's database read from the
# running pod), the hold, the carried files (SHA-256 except the bounded tzdata poll date),
# pages and feeds against the dumped database, the sampled files through the Gateway, and
# what the pod can reach. Restore checks all carried files by hash before the app starts.
# Verify makes read requests only
# and checks afterwards that the tables still equal the dump. It never sends the stored route
# token: the app logs request parameters.
# SOURCE_STOPPED=1: stop pinchflat, do not remove it; use for dump and verify.
set -euo pipefail
umask 077

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
# shellcheck source-path=SCRIPTDIR
. "$HERE/lib.sh"

NS=pinchflat
KS=pinchflat
APP=pinchflat
PORT=8945
FQDN=pinchflat.local.elmurphy.com
# The owner of the library; the Compose container is root, squashed to this user by the export.
RUN_UID=1215
SRC_VOL=/var/lib/docker/volumes/pinchflat-data/_data
SRC_DL=/mnt/data/media/youtube
DB=pinchflat.db
CARRY_DIRS="metadata extras"
HOLD_JOBS=${HOLD_JOBS:-1}
RESTORE_POD=pinchflat-restore
SAMPLE_NS=pinchflat-sample
DEV_DL_HOSTPATH=/var/lib/dev-volumes/pinchflat-downloads
SAMPLE_COUNT=${SAMPLE_COUNT:-2}
SAMPLE_MAX_MIB=${SAMPLE_MAX_MIB:-400}

UNFINISHED="state in ('available', 'scheduled', 'retryable', 'executing')"
# Jobs the app's own schedule inserts (config/runtime.exs, Oban.Plugins.Cron, and at start-up).
CRON_WORKERS="'Pinchflat.YtDlp.UpdateWorker', 'Pinchflat.Downloading.MediaRetentionWorker', 'Pinchflat.Downloading.MediaQualityUpgradeWorker'"
HOLD_SQL="update sources set retention_period_days = null where retention_period_days is not null; select 'retention=' || changes(); update media_profiles set redownload_delay_days = null where redownload_delay_days is not null; select 'redownload=' || changes(); update oban_jobs set state = 'cancelled', cancelled_at = strftime('%Y-%m-%dT%H:%M:%f', 'now') || '000Z' where $UNFINISHED; select 'jobs=' || changes();"
HOLD_WANT_SQL="select 'retention=' || (select count(*) from sources where retention_period_days is not null) || ' redownload=' || (select count(*) from media_profiles where redownload_delay_days is not null) || ' jobs=' || (select count(*) from oban_jobs where $UNFINISHED)"
# What is left for the hold to act on (all 0 when it is in place). The app's own scheduled
# jobs are short-lived and not counted.
HELD_SQL="select (select count(*) from sources where retention_period_days is not null) || ' ' || (select count(*) from media_profiles where redownload_delay_days is not null) || ' ' || (select count(*) from oban_jobs where $UNFINISHED and worker not in ($CRON_WORKERS))"
# The items the nightly workers would act on now, by the app's own rules
# (lib/pinchflat/media/media_query.ex at v2025.6.6: cullable, deletable_based_on_source_cutoff,
# upgradeable).
DUE_SQL="select (select count(*) from media_items mi join sources s on s.id = mi.source_id where mi.media_filepath is not null and ifnull(s.retention_period_days, 0) > 0 and datetime(mi.media_downloaded_at, '+' || s.retention_period_days || ' day') < datetime('now') and not ifnull(mi.prevent_culling, 0)) || ' ' || (select count(*) from media_items mi join sources s on s.id = mi.source_id where mi.media_filepath is not null and s.download_cutoff_date is not null and not (date(mi.uploaded_at) >= s.download_cutoff_date) and not ifnull(mi.prevent_culling, 0)) || ' ' || (select count(*) from media_items mi join sources s on s.id = mi.source_id join media_profiles mp on mp.id = s.media_profile_id where mi.media_filepath is not null and not ifnull(mi.prevent_download, 0) and mi.media_redownloaded_at is null and ifnull(mp.redownload_delay_days, 0) > 0 and date('now', '-' || mp.redownload_delay_days || ' day') > date(mi.uploaded_at) and date(mi.media_downloaded_at, '-' || mp.redownload_delay_days || ' day') < date(mi.uploaded_at))"

usage() { die "usage: $0 dump <dir> | restore <dir> | sample <dir> | verify <dir>"; }
kv() { awk -F= -v k="$1" '$1 == k { print substr($0, length(k) + 2) }' "$2"; }
now() { date +%s; }
sha() { shasum -a 256 | cut -c1-64; }
h16() { shasum -a 256 | cut -c1-16; }
# src_get <words>: src_run, retried once (SSH to docker-host times out now and then).
src_get() { src_run "$@" || { sleep 3; src_run "$@"; }; }
src_health() { src_get docker exec "$APP" curl -fsS "http://127.0.0.1:$PORT/healthcheck" 2>/dev/null | tr -d ' \n'; }

# ---------------------------------------------------------------- the database on this machine
tables() { sqlite3 "$1" "select name from sqlite_master where type='table' and name not like 'sqlite_%' order by 1"; }
# dbx <tar> <dir>: extract a throwaway copy of db/pinchflat.db (and its -wal) into <dir>.
dbx() {
  mkdir -p "$2"
  chmod 700 "$2"
  tar -C "$2" -xf "$1"
  [ -f "$2/db/$DB-wal" ] || : >"$2/db/$DB-wal"
}
# summarize <db> <out>: integrity=, count.<table>= and sha.<table>= (a hash of the sorted
# rendered rows) for every table. The same sqlite3 build renders the dump and the copy inside
# one verify run, so its rendering cannot differ between them; a recorded row hash is never
# compared across runs.
summarize() {
  local t
  {
    echo "integrity=$(sqlite3 "$1" 'PRAGMA integrity_check;' | tr '\n' ' ' | sed 's/ $//')"
    for t in $(tables "$1"); do
      echo "count.$t=$(sqlite3 "$1" "select count(*) from \"$t\"")"
      echo "sha.$t=$(sqlite3 -quote "$1" "select * from \"$t\"" | LC_ALL=C sort | h16)"
    done
  } >"$2"
  chmod 600 "$2"
}
sumcount() { sed -n "s/^count\\.$2=//p" "$1"; }
sumsha() { sed -n "s/^sha\\.$2=//p" "$1"; }
apply_hold() { sqlite3 "$1" "$HOLD_SQL" | tr '\n' ' ' | sed 's/ $//'; }

# tar_hashes <tar>: "sha256  path" of every regular file in a tar, without extracting it
# (the macOS filesystem is case-insensitive).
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

# ---------------------------------------------------------------- dump
# Frame short Docker queries on the source host, even when the command emits no newline.
dump_docker() {
  # shellcheck disable=SC2016
  src_framed sh -c 'text=$(docker "$@") && printf "%s\n" "$text" .complete' _ "$@"
}

# src_state: size, mtime and SHA-256 of the database and its -wal. Reads only.
src_state() { source_sqlite_files state "$SRC_VOL" "db/$DB" "db/$DB-wal"; }
src_dbtar() { source_sqlite_files tar "$SRC_VOL" "db/$DB" "db/$DB-wal"; }
src_filestar() {
  # shellcheck disable=SC2016,SC2086  # CARRY_DIRS is a word list
  src_run sudo -n sh -c 'cd "$1" || exit 1; shift; l=; for d in "$@"; do [ -d "$d" ] && l="$l $d"; done; exec tar -cf - -T /dev/null $l' _ "$SRC_VOL" $CARRY_DIRS 2>/dev/null
}
src_fileshashes() {
  # One read per consistency attempt; retry only the whole attempt.
  # shellcheck disable=SC2016,SC2086
  SOURCE_STOPPED=1 src_framed sudo -n sh -c 'cd "$1" || exit 1; shift
    for d in "$@"; do
      if [ -d "$d" ]; then
        printf "dir %s\n" "$d" && find "$d" -type f -exec sha256sum {} + || exit 1
      fi
    done
    printf "%s\n" .complete' _ "$SRC_VOL" $CARRY_DIRS | LC_ALL=C sort
}

tar_roots() {
  tar -tf "$1" | awk -v roots="$CARRY_DIRS" 'BEGIN {n=split(roots, a, " ")} {for (i=1; i<=n; i++) if ($0 == a[i] "/") print "dir " a[i]}' | LC_ALL=C sort
}

# fetch_db <tar>: stream the database files until the state before and after is identical.
# Sets ATTEMPTS and STATE.
fetch_db() {
  local out=$1 before after members expected
  ATTEMPTS=0
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    ATTEMPTS=$((ATTEMPTS + 1))
    # An intact tar can still omit or shorten a database member.
    if before=$(src_state) && [ -n "$before" ] &&
      src_dbtar >"$out.part" && tar_complete "$out.part" &&
      after=$(src_state) && [ "$before" = "$after" ] &&
      awk -v db="db/$DB" '$1 == db && $2+0 > 0 {d=1} END {exit !d}' <<<"$before" &&
      members=$(tar_hashes "$out.part" 2>/dev/null) &&
      expected=$(awk 'NF == 4 {print $4 "  " $1}' <<<"$before" | LC_ALL=C sort) &&
      [ "$members" = "$expected" ]; then
      if ! chmod 600 "$out.part" || ! mv "$out.part" "$out"; then break; fi
      STATE=$before
      return 0
    fi
    [ "$SOURCE_STOPPED" = 0 ] || break
    log "a database read failed or changed during the copy (attempt $ATTEMPTS); retrying"
    sleep 4
  done
  rm -f "$out.part"
  return 1
}

# analyze_dump <db tar> <summary out> <facts out>: runs in a subshell so that its own exit trap
# removes the throwaway copy (personal data) on failure too.
analyze_dump() (
  d=$(mktemp -d)
  trap 'rm -rf "$d"' EXIT
  dbx "$1" "$d"
  summarize "$d/db/$DB" "$2"
  {
    echo "schema_version=$(sqlite3 "$d/db/$DB" 'select max(version) from schema_migrations')"
    echo "yt_dlp_version=$(sqlite3 "$d/db/$DB" 'select yt_dlp_version from settings limit 1')"
    echo "hold_would_change=$(sqlite3 "$d/db/$DB" "$HOLD_WANT_SQL")"
    echo "downloaded_items=$(sqlite3 "$d/db/$DB" 'select count(*) from media_items where media_filepath is not null')"
  } >"$3"
)

cmd_dump() {
  local dir=${1:-} t0 n ok health list roots omitted layer image
  local count_re='files=[0-9]+ mib=[0-9]+'
  [ -n "$dir" ] || usage
  need ssh sqlite3 shasum tar python3
  t0=$(now)
  mkdir -p "$dir"
  chmod 700 "$dir"
  rm -f -- "$dir/record.txt" || die 'cannot invalidate the previous dump record'
  if [ "$SOURCE_STOPPED" = 0 ]; then
    health=$(dump_docker exec "$APP" curl -fsS "http://127.0.0.1:$PORT/healthcheck" | tr -d ' \n') &&
      [ "$health" = '{"status":"ok"}' ] || die "the original does not answer its healthcheck"
  fi
  log "database and -wal (read-only sudo tar, state compared before and after)"
  fetch_db "$dir/db.tar" || die "no consistent database copy after $ATTEMPTS attempts; run dump again"
  analyze_dump "$dir/db.tar" "$dir/summary.txt" "$dir/facts.part"
  grep -qx 'integrity=ok' "$dir/summary.txt" || die "integrity_check on the copy did not say ok"
  printf '%s\n' "$STATE" | awk '{ print $1 " size=" $2 " mtime=" $3 " sha256=" $4 }' >"$dir/source-files.txt"
  log "carried directories (read-only sudo tar, member hashes compared with a hash list taken after it)"
  ok=0
  for n in 1 2 3 4; do
    if src_filestar >"$dir/files.tar.part" && tar_complete "$dir/files.tar.part" &&
      tar_hashes "$dir/files.tar.part" >"$dir/files.sha.part" 2>/dev/null &&
      roots=$(tar_roots "$dir/files.tar.part" 2>/dev/null) &&
      list=$(src_fileshashes) &&
      [ "$roots" = "$(sed -n '/^dir /p' <<<"$list")" ] &&
      [ "$(<"$dir/files.sha.part")" = "$(sed '/^dir /d' <<<"$list")" ]; then
      ok=1
      break
    fi
    [ "$SOURCE_STOPPED" = 0 ] || break
    log "a carried file read failed or changed during the copy (attempt $n); retrying"
  done
  if [ "$ok" != 1 ]; then
    rm -f "$dir/files.tar.part" "$dir/files.sha.part"
    die "no consistent carried directories; run dump again"
  fi
  mv "$dir/files.tar.part" "$dir/files.tar"
  mv "$dir/files.sha.part" "$dir/files.sha"
  # What stays behind on docker-host, as counts.
  # shellcheck disable=SC2016
  omitted=$(src_framed sudo -n bash -o pipefail -c 'cd "$1" || exit 1
    files=0; mib=0
    if [ -d logs ]; then
      files=$(find logs -type f | wc -l) && mib=$(du -sm logs | cut -f1) || exit 1
    fi
    printf "logs files=%s mib=%s\n" "$files" "$mib" && printf "%s\n" .complete' _ "$SRC_VOL") &&
    [[ $omitted =~ ^logs\ ${count_re}$ ]] || die 'cannot read omitted-file counts'
  if [ "$SOURCE_STOPPED" = 1 ]; then
    layer='container-layer /tmp/pinchflat: not read from an exited container'
  else
    # The pinned Pinchflat image is Debian: /bin/sh lacks pipefail, but Bash is present.
    # Check the parent listing so a failed lookup does not count as an absent directory.
    # shellcheck disable=SC2016
    layer=$(src_framed docker exec "$APP" bash -o pipefail -c '
      root=$(find "$1" -mindepth 1 -maxdepth 1 -name pinchflat -print) || exit 1
      files=0; mib=0
      if [ -n "$root" ]; then
        [ -d "$root" ] && files=$(find "$root" -type f -printf "\n" | wc -l) &&
          mib=$(du -sm "$root" | cut -f1) || exit 1
      fi
      printf "container-layer /tmp/pinchflat files=%s mib=%s\n" "$files" "$mib" && printf "%s\n" .complete' _ /tmp) &&
      [[ $layer =~ ^container-layer\ /tmp/pinchflat\ ${count_re}$ ]] || die 'cannot read omitted container-layer counts'
  fi
  printf '%s\n' "$omitted" "$layer" >"$dir/not-carried.txt"
  image=$(dump_docker inspect "$APP" --format '{{.Config.Image}}') && [ -n "$image" ] || die 'cannot read the source image'
  {
    echo "dumped_at=$(date -u +%FT%TZ)"
    echo "image=$image"
    cat "$dir/facts.part"
    echo "attempts=$ATTEMPTS"
    echo "db.tar.sha256=$(sha <"$dir/db.tar")"
    echo "files.tar.sha256=$(sha <"$dir/files.tar")"
    echo "files.sha.sha256=$(sha <"$dir/files.sha")"
    echo "files.count=$(wc -l <"$dir/files.sha" | tr -d ' ')"
    echo "files.bytes=$(wc -c <"$dir/files.tar" | tr -d ' ')"
    echo "tables=$(grep -c '^count\.' "$dir/summary.txt")"
  } >"$dir/record.txt"
  rm -f "$dir/facts.part"
  chmod 600 "$dir"/*
  log "dumped in $(($(now) - t0)) s ($ATTEMPTS database attempt(s)); $(grep -E '^(image|schema_version|yt_dlp_version|hold_would_change|downloaded_items|files.count|files.bytes|tables)=' "$dir/record.txt" | sed -E 's/@sha256:([0-9a-f]{12})[0-9a-f]*/@\1/' | tr '\n' ' ')"
}

have_dump() {
  local f
  for f in db.tar files.tar files.sha record.txt summary.txt; do
    [ -f "$1/$f" ] || die "no complete dump in $1 ($f is missing; run dump first)"
  done
}

# ---------------------------------------------------------------- restore
PREP=
STOPPED=0
restore_state() {
  trap - EXIT
  set +e
  [ -z "$PREP" ] || rm -rf "$PREP"
  if [ "$STOPPED" = 1 ]; then
    timeout 120 kubectl delete pod "$RESTORE_POD" -n "$NS" --ignore-not-found --wait=true >/dev/null 2>&1
    log "resuming Flux and starting $APP"
    flux_resume "$KS"
    timeout 60 kubectl scale "deploy/$APP" -n "$NS" --replicas=1 >/dev/null
    timeout 330 kubectl rollout status "deploy/$APP" -n "$NS" --timeout=300s >&2
  fi
}
rx() { timeout 900 kubectl exec -n "$NS" "$RESTORE_POD" -- "$@" </dev/null; }

cmd_restore() {
  local dir=${1:-} image t0 want held
  [ -n "$dir" ] || usage
  have_dump "$dir"
  need kubectl sqlite3 tar shasum
  t0=$(now)
  # Parallel-run guard: the copy holds the original's subscriptions.
  refuse_cutover_egress "$NS" restore
  FAILS=0
  check dump.db.tar-sha256 "$(kv db.tar.sha256 "$dir/record.txt")" "$(sha <"$dir/db.tar")"
  check dump.files.tar-sha256 "$(kv files.tar.sha256 "$dir/record.txt")" "$(sha <"$dir/files.tar")"
  [ "$FAILS" = 0 ] || die "a dump file does not match its record"
  PREP=$(mktemp -d)
  chmod 700 "$PREP"
  trap restore_state EXIT
  # Ship one self-contained database file: fold the -wal into it on this machine (on the
  # extracted copy only), apply the hold, and carry no -wal or -shm.
  dbx "$dir/db.tar" "$PREP/x"
  sqlite3 "$PREP/x/db/$DB" 'PRAGMA wal_checkpoint(TRUNCATE);' >/dev/null
  if [ "$HOLD_JOBS" = 1 ]; then
    want=$(sqlite3 "$PREP/x/db/$DB" "$HOLD_WANT_SQL")
    check "restore.hold.rows-changed" "$want" "$(apply_hold "$PREP/x/db/$DB")"
    check "restore.hold.left-to-hold(retention redownload jobs)" "0 0 0" "$(sqlite3 "$PREP/x/db/$DB" "$HELD_SQL")"
    check "restore.hold.items-the-nightly-workers-would-act-on(cull cutoff upgrade)" "0 0 0" "$(sqlite3 "$PREP/x/db/$DB" "$DUE_SQL")"
    held=yes
  else
    log "HOLD_JOBS=0: the database is restored unchanged (cutover only)"
    held=no
  fi
  sqlite3 "$PREP/x/db/$DB" 'PRAGMA wal_checkpoint(TRUNCATE);' >/dev/null
  check restore.db.integrity-after-the-checkpoint ok "$(sqlite3 "$PREP/x/db/$DB" 'PRAGMA integrity_check;')"
  [ "$FAILS" = 0 ] || die "restore: the prepared database is not as expected; nothing was changed in the cluster"
  rm -f "$PREP/x/db/$DB-shm" "$PREP/x/db/$DB-wal"
  COPYFILE_DISABLE=1 tar -C "$PREP/x" -cf "$PREP/db.tar" "db/$DB"
  want=$({ cat "$dir/files.sha"; (cd "$PREP/x" && shasum -a 256 "db/$DB"); } | LC_ALL=C sort | sha)
  rm -rf "${PREP:?}/x"

  log "suspending Flux Kustomization $KS and stopping $APP"
  flux_suspend "$KS"
  STOPPED=1
  timeout 60 kubectl scale "deploy/$APP" -n "$NS" --replicas=0 >/dev/null
  timeout 200 kubectl wait --for=delete pod -l "app.kubernetes.io/name=$APP" -n "$NS" --timeout=180s >/dev/null
  image=$(timeout 60 kubectl get "deploy/$APP" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')
  timeout 120 kubectl delete pod "$RESTORE_POD" -n "$NS" --ignore-not-found --wait=true >/dev/null
  timeout 60 kubectl apply -n "$NS" -f - >/dev/null <<EOF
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
      image: $image
      command: [/bin/sleep, "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: [ALL]
      volumeMounts:
        - name: config
          mountPath: /config
  volumes:
    - name: config
      persistentVolumeClaim:
        claimName: config
EOF
  timeout 200 kubectl wait --for=condition=Ready "pod/$RESTORE_POD" -n "$NS" --timeout=180s >/dev/null
  rx find /config -mindepth 1 -delete
  # The top directory of the volume is root-owned: the archives hold entries, not ".".
  timeout 900 kubectl exec -i -n "$NS" "$RESTORE_POD" -- tar -C /config -o -xf - <"$PREP/db.tar"
  timeout 900 kubectl exec -i -n "$NS" "$RESTORE_POD" -- tar -C /config -o -xf - <"$dir/files.tar"
  rm -f "$PREP/db.tar"
  check "restore.volume-hash-list($(($(wc -l <"$dir/files.sha") + 1)) files)" "$want" "$(rx sh -c 'cd /config && find . -type f -exec sha256sum {} +' | sed 's#  \./#  #' | LC_ALL=C sort | sha)"
  check restore.files-not-owned-by-the-app-user 0 "$(rx sh -c "find /config -mindepth 1 ! -user $RUN_UID | wc -l" | tr -d ' ')"
  timeout 120 kubectl delete pod "$RESTORE_POD" -n "$NS" --wait=true >/dev/null
  if [ "$FAILS" -gt 0 ]; then die "restore: $FAILS check(s) FAILED"; fi
  log "restore finished in $(($(now) - t0)) s (hold applied: $held); the app starts when the trap scales it back up"
}

# ---------------------------------------------------------------- sample (dev only)
# The dev cluster cannot reach TrueNAS. Its stand-in for the downloads folder holds the
# smallest downloaded item of each of SAMPLE_COUNT sources, with its thumbnail and NFO file
# and the source's NFO and images, at the paths the dumped database stores, so the copy can
# stream real files. The selection is read from the dump; file names are written only to
# <dir>/sample.txt (mode 600). Pinchflat does not scan the folder by itself, so a partial
# folder changes nothing in its database.
SAMPLE_CLEAN=0
sample_cleanup() {
  trap - EXIT
  set +e
  [ -z "$PREP" ] || rm -rf "$PREP"
  if [ "$SAMPLE_CLEAN" = 1 ]; then
    timeout 180 kubectl delete namespace "$SAMPLE_NS" --ignore-not-found --wait=true >/dev/null 2>&1
  fi
}
sx() { timeout 1800 kubectl exec -n "$SAMPLE_NS" sample -- "$@" </dev/null; }
# One line per file: "<kind>\t<media item id or 0>\t<source id>\t<path>".
SAMPLE_SQL="with sel as (select id, source_id, min(media_size_bytes) from media_items where media_filepath like '/downloads/%' and media_size_bytes > 0 group by source_id order by 3, 1 limit %N%)
select 'media', mi.id, mi.source_id, mi.media_filepath from media_items mi join sel on sel.id = mi.id
union all select 'thumb', mi.id, mi.source_id, mi.thumbnail_filepath from media_items mi join sel on sel.id = mi.id where mi.thumbnail_filepath like '/downloads/%'
union all select 'item-nfo', mi.id, mi.source_id, mi.nfo_filepath from media_items mi join sel on sel.id = mi.id where mi.nfo_filepath like '/downloads/%'
union all select 'source-nfo', 0, s.id, s.nfo_filepath from sources s where s.id in (select source_id from sel) and s.nfo_filepath like '/downloads/%'
union all select 'poster', 0, s.id, s.poster_filepath from sources s where s.id in (select source_id from sel) and s.poster_filepath like '/downloads/%'
union all select 'fanart', 0, s.id, s.fanart_filepath from sources s where s.id in (select source_id from sel) and s.fanart_filepath like '/downloads/%'
union all select 'banner', 0, s.id, s.banner_filepath from sources s where s.id in (select source_id from sel) and s.banner_filepath like '/downloads/%'"

cmd_sample() {
  local dir=${1:-} image n total file rels=()
  [ -n "$dir" ] || usage
  have_dump "$dir"
  need kubectl ssh sqlite3 tar shasum
  timeout 60 kubectl get secret dev-ca -n cert-manager >/dev/null 2>&1 || die "refusing to run: this is not the dev cluster (no dev-ca secret)"
  [[ "$SAMPLE_COUNT" =~ ^[0-9]+$ ]] || die "SAMPLE_COUNT must be a number"
  FAILS=0
  trap sample_cleanup EXIT
  PREP=$(mktemp -d)
  chmod 700 "$PREP"
  dbx "$dir/db.tar" "$PREP/x"
  sqlite3 -separator "$(printf '\t')" "$PREP/x/db/$DB" "${SAMPLE_SQL//%N%/$SAMPLE_COUNT}" | LC_ALL=C sort -u >"$dir/sample.txt"
  total=$(sqlite3 "$PREP/x/db/$DB" "select coalesce(sum(m), 0) from (select min(media_size_bytes) m from media_items where media_filepath like '/downloads/%' and media_size_bytes > 0 group by source_id order by 1 limit $SAMPLE_COUNT)")
  rm -rf "$PREP"
  PREP=
  chmod 600 "$dir/sample.txt"
  n=$(wc -l <"$dir/sample.txt" | tr -d ' ')
  [ "$n" -gt 0 ] || die "the dump names no downloaded files"
  [ "$(awk -F'\t' 'NF != 4' "$dir/sample.txt" | wc -l | tr -d ' ')" = 0 ] || die "a selected path holds a tab or a line break"
  [ "$(awk -F'\t' '$4 !~ /^\/downloads\/./ || $4 ~ /(^|\/)\.\.(\/|$)/' "$dir/sample.txt" | wc -l | tr -d ' ')" = 0 ] || die "a selected path is outside /downloads"
  [ "$total" -le $((SAMPLE_MAX_MIB * 1048576)) ] || die "the sampled media is $((total / 1048576)) MiB, over the budget of $SAMPLE_MAX_MIB MiB (SAMPLE_MAX_MIB)"
  log "sample: $n files ($(awk -F'\t' '{ print $1 }' "$dir/sample.txt" | sort | uniq -c | awk '{ printf "%s %s, ", $1, $2 }' | sed 's/, $//')), media $((total / 1048576)) MiB (budget $SAMPLE_MAX_MIB MiB); the names are only in $dir/sample.txt"

  image=$(timeout 60 kubectl get "deploy/$APP" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')
  SAMPLE_CLEAN=1
  timeout 180 kubectl delete namespace "$SAMPLE_NS" --ignore-not-found --wait=true >/dev/null
  # A short-lived privileged namespace: the dev volume is a root-owned hostPath. A new
  # namespace has no default service account for a moment, so the apply is retried.
  for _ in $(seq 1 30); do
    if timeout 60 kubectl apply -f - >/dev/null 2>&1 <<EOF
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
      image: $image
      command: [/bin/sleep, "7200"]
      volumeMounts:
        - {name: downloads, mountPath: /dest}
  volumes:
    - name: downloads
      hostPath: {path: $DEV_DL_HOSTPATH, type: DirectoryOrCreate}
EOF
    then break; fi
    sleep 1
  done
  timeout 320 kubectl wait --for=condition=Ready pod/sample -n "$SAMPLE_NS" --timeout=300s >/dev/null
  sx find /dest -mindepth 1 -delete
  while IFS= read -r file; do rels+=("${file#/downloads/}"); done < <(awk -F'\t' '{ print $4 }' "$dir/sample.txt")
  log "copying ${#rels[@]} file(s) into the stand-in (read-only sudo tar on the source)"
  src_run sudo -n tar -C "$SRC_DL" -cf - -- "${rels[@]}" 2>/dev/null | timeout 1800 kubectl exec -i -n "$SAMPLE_NS" sample -- tar -C /dest --no-same-owner -xf -
  # shellcheck disable=SC2016  # expanded by the remote shell
  src_run sudo -n sh -c 'cd "$1" && shift && sha256sum -- "$@"' _ "$SRC_DL" "${rels[@]}" 2>/dev/null | sed 's#^\(.\{64\}  \)#\1/downloads/#' | LC_ALL=C sort >"$dir/sample-source-hashes.txt"
  sx chown -R "$RUN_UID:$RUN_UID" /dest
  sx sh -c 'cd /dest && find . -type f -exec sha256sum {} +' | sed 's#^\(.\{64\}  \)\./#\1/downloads/#' | LC_ALL=C sort >"$dir/sample-hashes.txt"
  chmod 600 "$dir/sample-source-hashes.txt" "$dir/sample-hashes.txt"
  check sample.files-in-the-stand-in "$n" "$(wc -l <"$dir/sample-hashes.txt" | tr -d ' ')"
  check sample.hashes-equal-the-source "$(sha <"$dir/sample-source-hashes.txt")" "$(sha <"$dir/sample-hashes.txt")"
  check sample.paths-are-the-selected-ones "$(awk -F'\t' '{ print $4 }' "$dir/sample.txt" | LC_ALL=C sort | sha)" "$(cut -c67- "$dir/sample-hashes.txt" | LC_ALL=C sort | sha)"
  # shellcheck disable=SC2016  # expanded in the pod
  check sample.media-bytes "$total" "$(sx sh -c 'find /dest -type f -name "*.mp4" -exec stat -c %s {} + | awk "{ s += \$1 } END { printf \"%.0f\\n\", s }"')"
  check sample.entries-not-owned-by-the-app-user 0 "$(sx sh -c "find /dest ! -user $RUN_UID | wc -l" | tr -d ' ')"
  if [ "$FAILS" -gt 0 ]; then die "sample: $FAILS check(s) FAILED"; fi
  log "sample finished"
}

# ---------------------------------------------------------------- verify
# Tables the app rewrites by itself while it runs: its job queue (start-up and daily jobs are
# added, and jobs older than 30 days are pruned) and the tasks that point at those jobs
# (deleted with them). They are reported as INFO. In settings, the two version columns are
# stamped at every start (the copy starts from the image's yt-dlp); the other columns must
# equal the dump. Every other table must equal the dump (with the hold applied to it when
# HOLD_JOBS=1).
VOLATILE="oban_jobs tasks settings"
SETTINGS_STAMPED="'yt_dlp_version', 'apprise_version'"

VERIFY_REPORTED=0
verify_cleanup() {
  local rc=$?
  trap - EXIT
  set +e
  [ -z "$WORK" ] || rm -rf "$WORK"
  if [ "$VERIFY_REPORTED" = 0 ]; then
    echo 'RESULT: verify aborted'
    [ "$rc" -ne 0 ] || rc=1
  fi
  exit "$rc"
}
px() { timeout 600 kubectl exec -n "$NS" "deploy/$APP" -c "$APP" -- "$@" </dev/null; }
gw_code() { gw_curl -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || true; }
gw_body() { gw_curl "$@" 2>/dev/null || true; }
# pod_curl <curl args...>: the HTTP status from the app's own curl (000 = no connection).
pod_curl() { px curl -s -o /dev/null -m 5 -w '%{http_code}' "$@" 2>/dev/null || true; }
# wfile <name>: the path of a file in $WORK as gw_curl's curl sees it.
wfile() { if [ "$MODE" = dev ]; then echo "/work/$1"; else echo "$WORK/$1"; fi; }
finish() {
  VERIFY_REPORTED=1
  echo "verify took $(($(now) - T0)) s"
  if [ "$FAILS" -gt 0 ]; then
    echo "RESULT: $FAILS check(s) FAILED"
    exit 1
  fi
  echo "RESULT: all checks passed"
}

pod_dbstate() { px sh -c "cd /config/db && for f in $DB $DB-wal; do [ -e \$f ] && stat -c '%n %s %Y' \$f; done; true"; }
# fetch_copy_db <tar>: the copy's database and -wal from the running pod, accepted when their
# size and mtime are the same before and after the stream. Sets COPY_TRIES.
fetch_copy_db() {
  local out=$1 before after n
  for n in 1 2 3 4 5 6; do
    COPY_TRIES=$n
    before=$(pod_dbstate)
    px sh -c "cd /config && l= && for f in db/$DB db/$DB-wal; do [ -e \$f ] && l=\"\$l \$f\"; done; tar -cf - \$l" >"$out" 2>/dev/null
    after=$(pod_dbstate)
    [ -n "$before" ] && [ "$before" = "$after" ] && return 0
    sleep 3
  done
  return 1
}
# stable_diff <expected summary> <copy summary>: the tables outside VOLATILE that differ.
stable_diff() {
  local t bad=
  while read -r t; do
    case " $VOLATILE " in *" $t "*) continue ;; esac
    if [ "$(sumcount "$1" "$t") $(sumsha "$1" "$t")" != "$(sumcount "$2" "$t") $(sumsha "$2" "$t")" ]; then bad="$bad $t"; fi
  done < <(grep '^count\.' "$1" | sed 's/^count\.//; s/=.*//')
  echo "${bad# }"
}
settings_hash() {
  local cols
  cols=$(sqlite3 "$1" "select group_concat('\"' || name || '\"', ', ') from pragma_table_info('settings') where name not in ($SETTINGS_STAMPED)")
  sqlite3 -quote "$1" "select $cols from settings order by id" | h16
}
gw_wait() {
  local n
  for n in $(seq 1 60); do
    [ "$(gw_code "https://$FQDN/healthcheck")" = 200 ] && return 0
    sleep 5
  done
  return 1
}

# tzdata v1.1.3 lib/tzdata/data_loader.ex writes its UTC date before the HTTP request,
# even on a blocked poll. Only this exact path uses a date comparison instead of SHA-256.
TZDATA_POLL=extras/elixir_tz_data/latest_remote_poll.txt
without_poll_stamp() { awk -v path="$TZDATA_POLL" 'substr($0, 67) != path' "$1"; }
verify_poll_date() {
  local dates clock dump copy status
  clock=$(px date -u +%s)
  # Preserve the line ending and reject non-regular files. Read at most one byte more
  # than the longest allowed value (10 date bytes and an optional newline).
  # shellcheck disable=SC2016  # expanded in the pod
  px sh -c 'if [ -f "$1" ] && [ ! -L "$1" ]; then printf "file\n"; head -c 12 "$1"; fi' _ "/config/$TZDATA_POLL" >"$WORK/poll-date"
  dates=$(python3 -I -c '
import datetime as dt
import re
import sys
import tarfile


def parse(raw):
    match = re.fullmatch(rb"([1-9][0-9]{0,3})-([1-9][0-9]?)-([1-9][0-9]?)\n?", raw)
    if match is None:
        return "invalid", None
    try:
        date = dt.date(*map(int, match.groups()))
    except ValueError:
        return "invalid", None
    return raw.rstrip(b"\n").decode("ascii"), date


archive, path, copy_path, clock = sys.argv[1:]
with tarfile.open(archive) as tar:
    try:
        member = tar.getmember(path)
    except KeyError:
        dump = "missing", None
    else:
        dump = parse(tar.extractfile(member).read(12)) if member.isfile() else ("invalid", None)
with open(copy_path, "rb") as f:
    copy = parse(f.read(12)) if f.readline() == b"file\n" else ("missing", None)
latest = dt.datetime.fromtimestamp(int(clock), dt.timezone.utc).date() + dt.timedelta(days=1)
valid = dump[1] is not None and copy[1] is not None and dump[1] <= copy[1] <= latest
print(dump[0], copy[0], "yes" if valid else "no")
' "$1/files.tar" "$TZDATA_POLL" "$WORK/poll-date" "$clock")
  read -r dump copy status <<<"$dates"
  echo "INFO tzdata poll date: dump=$dump copy=$copy"
  check files.tzdata-poll-date-in-range yes "$status"
}

cmd_verify() {
  local dir=${1:-} got want u E C n t vol nstable ids id sid mid kind path uuid suuid oip line counts i
  [ -n "$dir" ] || usage
  have_dump "$dir"
  need kubectl ssh jq shasum sqlite3 tar awk python3
  FAILS=0
  T0=$(now)
  gw_setup "$FQDN"
  u=https://$FQDN
  E=$WORK/e/db/$DB
  C=$WORK/c/db/$DB
  echo "flux Kustomization $KS spec.suspend=$(timeout 60 kubectl get ks "$KS" -n flux-system -o jsonpath='{.spec.suspend}') HOLD_JOBS=$HOLD_JOBS"
  check dump.db.tar-sha256 "$(kv db.tar.sha256 "$dir/record.txt")" "$(sha <"$dir/db.tar")"
  check dump.files.tar-sha256 "$(kv files.tar.sha256 "$dir/record.txt")" "$(sha <"$dir/files.tar")"
  check dump.files.sha-sha256 "$(kv files.sha.sha256 "$dir/record.txt")" "$(sha <"$dir/files.sha")"
  check namespace.pod-security-enforce restricted "$(timeout 60 kubectl get ns "$NS" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')"
  got=$(timeout 60 kubectl get "deploy/$APP" -n "$NS" -o jsonpath='{.status.readyReplicas}')
  check ready-replicas 1 "$got"
  if [ "$got" != 1 ]; then
    echo "INFO $APP is not running: its other checks are skipped"
    finish
  fi
  check route.accepted-at-current-generation "True True yes" "$(timeout 60 kubectl get httproute "$APP" -n "$NS" -o json | jq -r '. as $r | .status.parents[0].conditions as $c | "\($c[] | select(.type == "Accepted") | .status) \($c[] | select(.type == "ResolvedRefs") | .status) \(if ([$c[].observedGeneration] | min) == $r.metadata.generation then "yes" else "no" end)"')"
  check persistence.config-is-on-its-claim yes "$(on_claim "$NS" "deploy/$APP" /config config)"
  # shellcheck disable=SC2016  # expanded in the pod
  check pod.user-of-the-app-process "beam.smp $RUN_UID:$RUN_UID" "$(px sh -c 'echo "$(cat /proc/1/comm) $(stat -c %u:%g /proc/1)"')"
  check pod.root-filesystem read-only "$(px sh -c 'if touch /app/.w 2>/dev/null; then echo writable; else echo read-only; fi')"
  # shellcheck disable=SC2016  # an awk program run in the pod
  got=$(px awk '$5 == "/downloads" { split($6, o, ","); print o[1] }' /proc/self/mountinfo)
  if [ "$HOLD_JOBS" = 1 ]; then check pod.downloads-mount-before-cutover ro "$got"; else echo "INFO /downloads mount flag: $got"; fi

  echo "# image and the original (docker inspect, and its healthcheck request inside the container)"
  want=$(kv image "$dir/record.txt")
  check image.copy-equals-original-at-dump "$want" "$(timeout 60 kubectl get "deploy/$APP" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')"
  check image.original-now-equals-dump "$want" "$(src_get docker inspect "$APP" --format '{{.Config.Image}}')"
  if [ "$SOURCE_STOPPED" = 1 ]; then source_check_exited "$APP"
  else check original-healthcheck '{"status":"ok"}' "$(src_health)"; fi

  echo "# through the Gateway (verified TLS, mode=$MODE)"
  if gw_wait; then got=yes; else got=no; fi
  check gw.healthcheck-answers-200 yes "$got"
  check gw.healthcheck-body '{"status":"ok"}' "$(gw_body "$u/healthcheck" | tr -d ' \n')"
  check "gw.pages(root sources media_profiles settings app_info)" "200 200 200 200 200" "$(gw_code "$u/") $(gw_code "$u/sources") $(gw_code "$u/media_profiles") $(gw_code "$u/settings") $(gw_code "$u/app_info")"
  check gw.opml-without-the-route-token 401 "$(gw_code "$u/sources/opml")"
  got=$({ GW_MAX_TIME=5 gw_curl -i --http1.1 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "$u/live/websocket?vsn=2.0.0" 2>/dev/null || true; } | head -1 | tr -d '\r')
  check gw.liveview-websocket-upgrade "HTTP/1.1 101 Switching Protocols" "$got"

  echo "# database: the copy read from the running pod against the dump (both rendered by this machine's sqlite3 in this run)"
  dbx "$dir/db.tar" "$WORK/e"
  summarize "$E" "$WORK/dump.sum"
  check db.dump-integrity-and-counts-vs-record "$(grep -E '^(integrity|count\.)' "$dir/summary.txt" | h16)" "$(grep -E '^(integrity|count\.)' "$WORK/dump.sum" | h16)"
  sqlite3 "$E" "select id from oban_jobs where $UNFINISHED order by id" >"$WORK/dump-unfinished.txt"
  if [ "$HOLD_JOBS" = 1 ]; then
    echo "INFO the hold applied to the scratch copy of the dump, as restore does: $(apply_hold "$E")"
    summarize "$E" "$WORK/exp.sum"
  else
    cp "$WORK/dump.sum" "$WORK/exp.sum"
  fi
  if fetch_copy_db "$WORK/copy.tar"; then got=yes; else got=no; fi
  check db.read-with-unchanged-files yes "$got"
  dbx "$WORK/copy.tar" "$WORK/c"
  rm -f "$WORK/copy.tar"
  [ -s "$C" ] || : >"$C"
  summarize "$C" "$WORK/copy.sum" 2>/dev/null || true
  check db.integrity_check ok "$(sed -n 's/^integrity=//p' "$WORK/copy.sum")"
  check db.table-list "$(grep '^count\.' "$WORK/exp.sum" | cut -d= -f1 | h16)" "$(grep '^count\.' "$WORK/copy.sum" | cut -d= -f1 | h16)"
  check db.schema-version "$(kv schema_version "$dir/record.txt")" "$(sqlite3 "$C" 'select max(version) from schema_migrations' 2>/dev/null || true)"
  nstable=$(($(grep -c '^count\.' "$WORK/exp.sum") - $(wc -w <<<"$VOLATILE")))
  check "db.stable-tables-differing($nstable tables by count and row hash)" "" "$(stable_diff "$WORK/exp.sum" "$WORK/copy.sum")"
  check db.settings-apart-from-the-stamped-versions "$(settings_hash "$E")" "$(settings_hash "$C" 2>/dev/null || true)"
  vol=
  for t in oban_jobs tasks; do vol="$vol $t=$(sumcount "$WORK/exp.sum" "$t")->$(sumcount "$WORK/copy.sum" "$t")"; done
  echo "INFO tables the app rewrites by itself (rows dump->copy, read in $COPY_TRIES attempt(s)):$vol"
  echo "INFO yt-dlp version stored by the original at dump -> stored by the copy (the binary it runs): $(kv yt_dlp_version "$dir/record.txt") -> $(sqlite3 "$C" 'select yt_dlp_version from settings limit 1' 2>/dev/null || true)"
  echo "INFO jobs in the copy by state: $(sqlite3 "$C" "select state || '=' || count(*) from oban_jobs group by state order by 1" 2>/dev/null | tr '\n' ' ')"
  if [ "$HOLD_JOBS" = 1 ]; then
    echo "# the hold (until cutover)"
    check "hold.left-to-hold(retention redownload jobs)" "0 0 0" "$(sqlite3 "$C" "$HELD_SQL" 2>/dev/null || true)"
    check "hold.items-the-nightly-workers-would-act-on(cull cutoff upgrade)" "0 0 0" "$(sqlite3 "$C" "$DUE_SQL" 2>/dev/null || true)"
    ids=$(paste -sd, - <"$WORK/dump-unfinished.txt")
    check "hold.jobs-unfinished-in-the-dump-and-not-cancelled-in-the-copy($(wc -l <"$WORK/dump-unfinished.txt" | tr -d ' ') jobs)" 0 "$(sqlite3 "$C" "select count(*) from oban_jobs where id in (${ids:-0}) and state != 'cancelled'" 2>/dev/null || true)"
    check hold.jobs-that-failed-or-retried-on-the-copy 0 "$(sqlite3 "$C" "attach '$E' as e; select count(*) from main.oban_jobs where state in ('retryable', 'discarded') and id not in (select id from e.oban_jobs where state in ('retryable', 'discarded'))" 2>/dev/null || true)"
  else
    echo "INFO HOLD_JOBS=0: left to hold (retention redownload jobs): $(sqlite3 "$C" "$HELD_SQL" 2>/dev/null || true); items the nightly workers would act on (cull cutoff upgrade): $(sqlite3 "$C" "$DUE_SQL" 2>/dev/null || true)"
  fi

  echo "# carried files on the volume against the dump's hash list"
  # shellcheck disable=SC2086  # CARRY_DIRS is a word list
  px sh -c "cd /config && for d in $CARRY_DIRS; do [ -d \$d ] && find \$d -type f -exec sha256sum {} +; done; true" | LC_ALL=C sort >"$WORK/vol.sha"
  without_poll_stamp "$dir/files.sha" >"$WORK/dump-strict.sha"
  without_poll_stamp "$WORK/vol.sha" >"$WORK/vol-strict.sha"
  check "files.dumped-missing-or-different($(wc -l <"$WORK/dump-strict.sha" | tr -d ' ') files)" 0 "$(LC_ALL=C comm -23 "$WORK/dump-strict.sha" "$WORK/vol-strict.sha" | wc -l | tr -d ' ')"
  echo "INFO carried-directory files the copy added (excluding the poll stamp): $(LC_ALL=C comm -13 "$WORK/dump-strict.sha" "$WORK/vol-strict.sha" | wc -l | tr -d ' ')"
  verify_poll_date "$dir"
  sqlite3 "$E" "select metadata_filepath from media_metadata where metadata_filepath like '/config/%' union select thumbnail_filepath from media_metadata where thumbnail_filepath like '/config/%' union select metadata_filepath from source_metadata where metadata_filepath like '/config/%' union select fanart_filepath from source_metadata where fanart_filepath like '/config/%' union select poster_filepath from source_metadata where poster_filepath like '/config/%' union select banner_filepath from source_metadata where banner_filepath like '/config/%'" >"$WORK/dbpaths.txt"
  want=$(LC_ALL=C comm -23 <(sed 's#^/config/##' "$WORK/dbpaths.txt" | LC_ALL=C sort) <(cut -c67- "$dir/files.sha" | LC_ALL=C sort) | wc -l | tr -d ' ')
  # shellcheck disable=SC2016  # expanded in the pod
  got=$(timeout 600 kubectl exec -i -n "$NS" "deploy/$APP" -c "$APP" -- sh -c 'n=0; while IFS= read -r f; do [ -f "$f" ] || n=$((n + 1)); done; echo $n' <"$WORK/dbpaths.txt")
  check "files.paths-the-database-names-under-config-missing-as-in-the-dump($(wc -l <"$WORK/dbpaths.txt" | tr -d ' ') paths)" "$want" "$got"

  echo "# pages and feeds on the copy against the dumped database (ids and counts only)"
  n=0
  ids=$(sqlite3 "$E" 'select id from sources order by id')
  for id in $ids; do [ "$(gw_code "$u/sources/$id")" = 200 ] && n=$((n + 1)); done
  check pages.source-pages-answering-200 "$(wc -w <<<"$ids" | tr -d ' ')" "$n"
  n=0
  ids=$(sqlite3 "$E" 'select id from media_profiles order by id')
  for id in $ids; do [ "$(gw_code "$u/media_profiles/$id")" = 200 ] && n=$((n + 1)); done
  check pages.media-profile-pages-answering-200 "$(wc -w <<<"$ids" | tr -d ' ')" "$n"
  echo "INFO a source id that is not in the dump answers: $(gw_code "$u/sources/$(sqlite3 "$E" 'select max(id) + 1000 from sources')")"
  if [ -f "$dir/sample.txt" ] && [ -f "$dir/sample-source-hashes.txt" ]; then
    echo "# sampled files: on the mount, and through the Gateway"
    awk -F'\t' '{ print $4 }' "$dir/sample.txt" >"$WORK/sample-paths.txt"
    # shellcheck disable=SC2016  # expanded in the pod
    got=$(timeout 900 kubectl exec -i -n "$NS" "deploy/$APP" -c "$APP" -- sh -c 'while IFS= read -r f; do sha256sum "$f" 2>/dev/null; done' <"$WORK/sample-paths.txt" | LC_ALL=C sort | sha)
    check "sample.files-on-the-mount-equal-the-source($(wc -l <"$WORK/sample-paths.txt" | tr -d ' ') files)" "$(sha <"$dir/sample-source-hashes.txt")" "$got"
    # A feed lists the downloaded items whose file exists: the sampled ones.
    want=
    counts=
    for id in $(sqlite3 "$E" 'select id from sources order by id'); do
      suuid=$(sqlite3 "$E" "select uuid from sources where id = $id")
      want="$want $(awk -F'\t' -v s="$id" '$1 == "media" && $3 == s' "$dir/sample.txt" | wc -l | tr -d ' ')"
      counts="$counts $({ gw_body "$u/sources/$suuid/feed" | grep -c '<item>'; } || true)"
    done
    check pages.feed-items-per-source "${want# }" "${counts# }"
    i=0
    # shellcheck disable=SC2094  # sample.txt is only read, here and inside the loop
    while IFS=$'\t' read -r -u 3 kind mid sid path; do
      [ "$kind" = media ] || continue
      i=$((i + 1))
      uuid=$(sqlite3 "$E" "select uuid from media_items where id = $mid")
      suuid=$(sqlite3 "$E" "select uuid from sources where id = $sid")
      want=$(awk -v p="$path" 'substr($0, 67) == p { print substr($0, 1, 64) }' "$dir/sample-source-hashes.txt")
      [ -n "$want" ] || want=no-source-hash
      check "sample.item-$i.stream-through-the-gateway-equals-the-source" "200 $want" "$(gw_code "$u/media/$uuid/stream") $(GW_MAX_TIME=600 gw_body "$u/media/$uuid/stream" | sha)"
      check "sample.item-$i.range-request(first 1024 bytes)" "206 $(px head -c 1024 "$path" 2>/dev/null | sha)" "$(gw_code -r 0-1023 "$u/media/$uuid/stream") $(gw_body -r 0-1023 "$u/media/$uuid/stream" | sha)"
      line=$(awk -F'\t' -v m="$mid" '$1 == "thumb" && $2 == m { print $4 }' "$dir/sample.txt")
      if [ -n "$line" ]; then
        check "sample.item-$i.episode-image-equals-the-source" "200 $(awk -v p="$line" 'substr($0, 67) == p { print substr($0, 1, 64) }' "$dir/sample-source-hashes.txt")" "$(gw_code "$u/media/$uuid/episode_image") $(gw_body "$u/media/$uuid/episode_image" | sha)"
      fi
      got=$(gw_body "$u/sources/$suuid/feed_image" | sha)
      want=$(awk -F'\t' -v s="$sid" '($1 == "poster" || $1 == "fanart" || $1 == "banner" || $1 == "thumb") && $3 == s { print $4 }' "$dir/sample.txt" | while IFS= read -r line; do awk -v p="$line" 'substr($0, 67) == p { print substr($0, 1, 64) }' "$dir/sample-source-hashes.txt"; done | grep -c -x "$got" || true)
      check "sample.item-$i.feed-image-is-a-sampled-image-of-its-source" "200 yes" "$(gw_code "$u/sources/$suuid/feed_image") $([ "$want" -ge 1 ] && echo yes || echo no)"
      check "sample.item-$i.media-page" 200 "$(gw_code "$u/sources/$sid/media/$mid")"
      sqlite3 "$E" "select title from media_items where id = $mid" | tr -d '\n' >"$WORK/q"
      got=$({ gw_body -G --data-urlencode "q@$(wfile q)" "$u/search" | grep -c -F "/sources/$sid/media/$mid\""; } || true)
      check "sample.item-$i.search-by-its-title-links-to-it" yes "$([ "${got:-0}" -ge 1 ] && echo yes || echo no)"
      rm -f "$WORK/q"
    done 3<"$dir/sample.txt"
  else
    echo "INFO no sample in $dir (sample.txt): the per-file checks are skipped"
  fi

  echo "# the requests above changed nothing: the tables read again"
  rm -rf "$WORK/c"
  if fetch_copy_db "$WORK/copy.tar"; then got=yes; else got=no; fi
  dbx "$WORK/copy.tar" "$WORK/c"
  rm -f "$WORK/copy.tar"
  [ -s "$C" ] || : >"$C"
  summarize "$C" "$WORK/copy2.sum" 2>/dev/null || true
  check "db.after-the-requests.stable-tables-differing($nstable tables)" "yes " "$got $(stable_diff "$WORK/exp.sum" "$WORK/copy2.sum")"
  check db.after-the-requests.settings "$(settings_hash "$E")" "$(settings_hash "$C" 2>/dev/null || true)"

  echo "# what the pod can reach (its own curl; 000 = no connection)"
  check net.to-the-internet-is-blocked "000 000 000" "$(pod_curl https://1.1.1.1/) $(pod_curl -4 https://www.youtube.com/) $(pod_curl https://github.com/)"
  check net.to-the-api-server-is-blocked 000 "$(pod_curl -k https://kubernetes.default.svc/version)"
  oip=$({ px getent hosts "$FQDN" 2>/dev/null || true; } | awk '{ print $1; exit }')
  if [ -n "$oip" ] && [ "$oip" != "$GW_IP" ]; then
    check net.to-the-original-by-its-dns-address-is-blocked 000 "$(pod_curl -k --resolve "$FQDN:443:$oip" "https://$FQDN/healthcheck")"
  else
    echo "INFO $FQDN resolves to the Gateway or not at all from the pod: no original to stay away from"
  fi
  echo "INFO before cutover: cutover egress policies applied in $NS: $(timeout 60 kubectl get ciliumnetworkpolicy -n "$NS" -o name | grep -c egress-internet || true)"
  echo "INFO pod log lines by level: $(timeout 60 kubectl logs -n "$NS" "deploy/$APP" -c "$APP" --tail=-1 2>/dev/null | grep -o -E '\[(debug|info|notice|warning|error|critical)\]' | sort | uniq -c | awk '{ printf "%s=%s ", $2, $1 }')"
  echo "INFO files below /tmp in the pod: $(px sh -c 'find /tmp -type f | wc -l' | tr -d ' ')"
  echo "INFO working set (MiB, kubelet summary API): $(timeout 60 kubectl get --raw "/api/v1/nodes/$(timeout 60 kubectl get pod -n "$NS" -l "app.kubernetes.io/name=$APP" -o jsonpath='{.items[0].spec.nodeName}')/proxy/stats/summary" | jq -r --arg ns "$NS" '[.pods[] | select(.podRef.namespace == $ns) | .memory.workingSetBytes / 1048576 | floor] | join(", ")')"
  finish
}

case "${1:-}" in
  dump) source_dump cmd_dump "${2:-}" "exited:$APP" ;;
  restore) shift; cmd_restore "$@" ;;
  sample) shift; cmd_sample "$@" ;;
  verify) shift; trap verify_cleanup EXIT; source_validate_mode; cmd_verify "$@" ;;
  *) usage ;;
esac
