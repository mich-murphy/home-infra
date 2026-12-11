#!/usr/bin/env bash
# Radarr, Sonarr, Lidarr and Prowlarr migration (Compose project `arrs`, namespace `arrs`).
# Dump from docker-host (read-only), restore into the cluster KUBECONFIG points at, create
# the dev stand-in for the media export, and verify the copies.
#
#   MIGRATE_SOURCE_HOST=user@host arrs.sh dump <dir>
#   arrs.sh restore <dir>
#   arrs.sh sample <dir>                                   # DEV ONLY
#   MIGRATE_SOURCE_HOST=user@host arrs.sh verify <dir>
#   VERIFY_ROUTES=1 (verify) checks Radarr and Sonarr's Plex and Jellyfin routes.
#     Run before enabling arrs internet egress: the native Plex test tries plex.tv too.
#   APPS="radarr sonarr" limits any command to some of the four.
#
# What is carried per app (and why): <app>.db with its -wal and -shm and config.xml (the
# state: library, history, settings, users, the app's API key), MediaCover/ (posters; the copy
# has no internet to fetch them again), asp/ (the keys that keep browser logins valid) and,
# for Prowlarr, Definitions/ (indexer definitions, downloaded from the internet).
# Not carried, recorded as counts in not-carried.txt: logs/ and logs.db (the original's
# history), Backups/ (the app's own scheduled zips of the same database), Sentry/ and the pid
# file.
#
# Dump method: the database is in WAL mode, so the three files are read together in one
# `sudo tar` stream (https://www.sqlite.org/wal.html). A copy taken while a writer is active
# may be inconsistent (https://www.sqlite.org/howtocorrupt.html), so dump records size, mtime
# and SHA-256 of the files before and after the stream and retries until they are identical,
# then runs PRAGMA integrity_check on a laptop copy. The other files are a second stream,
# accepted when the hashes of the tar's members equal a hash list taken on the source after it.
# Nothing is written on docker-host and nothing is stopped.
#
# verify compares each copy with the dump and with the original: the dump files against their
# record, image and version, config.xml, every table by count and row hash (the copy's
# database read from the running pod), the carried files, the API with the copy's own key
# against the dumped database, one poster through the Gateway, and what each pod can reach.
#
# Until cutover the copies have no internet, no route to the download clients and a read-only
# library mount: a second copy would otherwise grab, rename and import on the same library.
# SOURCE_STOPPED=1: stop the apps selected by APPS, without removing them, for dump and verify.
set -euo pipefail
umask 077

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
# shellcheck source-path=SCRIPTDIR
. "$HERE/lib.sh"

NS=arrs
KS=arrs
APPS=${APPS:-"radarr sonarr lidarr prowlarr"}
CARRY_DIRS="MediaCover asp Definitions"
SAMPLE_NS=arrs-sample
DEV_MEDIA_HOSTPATH=/var/lib/dev-volumes/arrs-media
DEV_MUSIC_HOSTPATH=/var/lib/dev-volumes/arrs-music
# The user the Compose containers drop to and the owner of the library.
RUN_UID=1215

usage() { die "usage: $0 dump <dir> | restore <dir> | sample <dir> | verify <dir>"; }
kv() { awk -F= -v k="$1" '$1 == k { print substr($0, length(k) + 2) }' "$2"; }
now() { date +%s; }
sha() { shasum -a 256 | cut -c1-64; }
h16() { shasum -a 256 | cut -c1-16; }
port_of() { case $1 in radarr) echo 7878 ;; sonarr) echo 8989 ;; lidarr) echo 8686 ;; prowlarr) echo 9696 ;; *) die "unknown app $1" ;; esac; }
api_of() { case $1 in radarr | sonarr) echo v3 ;; *) echo v1 ;; esac; }
src_dir() { echo "/var/lib/docker/volumes/$1-data/_data"; }
db_files() { echo "$1.db $1.db-wal $1.db-shm"; }
# src_get <words>: src_run, retried once (SSH to docker-host times out now and then).
src_get() { src_run "$@" || { sleep 3; src_run "$@"; }; }

# ---------------------------------------------------------------- dump
# Frame short Docker queries on the source host, even when the command emits no newline.
dump_docker() {
  # shellcheck disable=SC2016
  src_framed sh -c 'text=$(docker "$@") && printf "%s\n" "$text" .complete' _ "$@"
}

# src_state <app>: size, mtime and SHA-256 of the database files and config.xml. Reads only.
src_state() {
  source_sqlite_files state "$(src_dir "$1")" "$1.db" "$1.db-wal" "$1.db-shm" config.xml
}
# src_dbtar <app>: the same files as one tar stream on stdout (read-only sudo tar).
src_dbtar() {
  source_sqlite_files tar "$(src_dir "$1")" "$1.db" "$1.db-wal" "$1.db-shm" config.xml
}
# src_filestar <app>: the carried directories that exist, as one tar stream.
src_filestar() {
  # shellcheck disable=SC2016,SC2086
  src_run sudo -n sh -c 'cd "$1" || exit 1; shift; l=; for d in "$@"; do [ -d "$d" ] && l="$l $d"; done; exec tar -cf - -T /dev/null $l' _ "$(src_dir "$1")" $CARRY_DIRS 2>/dev/null
}
# src_fileshashes <app>: regular file hashes and the required directory roots.
src_fileshashes() {
  # One read per consistency attempt; retry only the whole attempt.
  # shellcheck disable=SC2016,SC2086
  SOURCE_STOPPED=1 src_framed sudo -n sh -c 'cd "$1" || exit 1; shift
    for d in "$@"; do
      if [ -d "$d" ]; then
        printf "dir %s\n" "$d" && find "$d" -type f -exec sha256sum {} + || exit 1
      fi
    done
    printf "%s\n" .complete' _ "$(src_dir "$1")" $CARRY_DIRS | LC_ALL=C sort
}

tar_roots() {
  tar -tf "$1" | awk -v roots="$CARRY_DIRS" 'BEGIN {n=split(roots, a, " ")} {for (i=1; i<=n; i++) if ($0 == a[i] "/") print "dir " a[i]}' | LC_ALL=C sort
}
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

# fetch_db <app> <tar>: stream the database files until the state before and after is
# identical. Sets ATTEMPTS and STATE.
fetch_db() {
  local app=$1 out=$2 before after members expected
  ATTEMPTS=0
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    ATTEMPTS=$((ATTEMPTS + 1))
    # Called in a conditional; check each read and compare the archive to the source hashes.
    if before=$(src_state "$app") && [ -n "$before" ] &&
      src_dbtar "$app" >"$out.part" && tar_complete "$out.part" &&
      after=$(src_state "$app") && [ "$before" = "$after" ] &&
      awk -v db="$app.db" '$1 == db && $2+0 > 0 {d=1} $1 == "config.xml" && $2+0 > 0 {c=1} END {exit !(d && c)}' <<<"$before" &&
      members=$(tar_hashes "$out.part" 2>/dev/null) &&
      expected=$(awk 'NF == 4 {print $4 "  " $1}' <<<"$before" | LC_ALL=C sort) &&
      [ "$members" = "$expected" ]; then
      if ! chmod 600 "$out.part" || ! mv "$out.part" "$out"; then break; fi
      STATE=$before
      return 0
    fi
    [ "$SOURCE_STOPPED" = 0 ] || break
    log "$app: a database read failed or changed during the copy (attempt $ATTEMPTS); retrying"
    sleep 2
  done
  rm -f "$out.part"
  return 1
}

tables() { sqlite3 "$1" "select name from sqlite_master where type='table' and name not like 'sqlite_%' order by 1"; }

# analyze <app> <db tar> <out>: extract a throwaway copy on this machine, run
# integrity_check, and write integrity=, count.<table>= and sha.<table>= (a hash of the sorted
# rendered rows) for every table. Runs in a subshell so that its own exit trap removes the
# throwaway copy (personal data) on failure too. The same sqlite3 build renders the dump and
# the copy inside one verify run, so its rendering of REAL values cannot differ between them.
analyze() (
  local app=$1 tar=$2 out=$3 t d integ
  d=$(mktemp -d)
  trap 'rm -rf "$d"' EXIT
  chmod 700 "$d"
  tar -C "$d" -xf "$tar"
  [ -f "$d/$app.db-wal" ] || : >"$d/$app.db-wal"
  integ=$(sqlite3 "$d/$app.db" 'PRAGMA integrity_check;' | tr '\n' ' ' | sed 's/ $//')
  {
    echo "integrity=$integ"
    for t in $(tables "$d/$app.db"); do
      echo "count.$t=$(sqlite3 "$d/$app.db" "select count(*) from \"$t\"")"
      echo "sha.$t=$(sqlite3 "$d/$app.db" "select * from \"$t\"" | LC_ALL=C sort | h16)"
    done
  } >"$out"
  chmod 600 "$out"
)

dump_app() {
  local app=$1 d=$2/$1 t0 n ok image pkg ping list roots omitted
  t0=$(now)
  mkdir -p "$d"
  chmod 700 "$d"
  rm -f -- "$d/record.txt" || die "$app: cannot invalidate the previous dump record"
  if [ "$SOURCE_STOPPED" = 0 ]; then
    ping=$(dump_docker exec "$app" curl -fsS "http://127.0.0.1:$(port_of "$app")/ping" | tr -d ' \n') &&
      [ "$ping" = '{"status":"OK"}' ] || die "$app: the original does not answer /ping"
  fi
  log "$app: database files and config.xml (read-only sudo tar, state compared before and after)"
  fetch_db "$app" "$d/db.tar" || die "$app: no consistent database copy after $ATTEMPTS attempts; run dump again"
  analyze "$app" "$d/db.tar" "$d/summary.txt"
  grep -qx 'integrity=ok' "$d/summary.txt" || die "$app: integrity_check on the copy did not say ok"
  printf '%s\n' "$STATE" | awk '{ print $1 " size=" $2 " mtime=" $3 " sha256=" $4 }' >"$d/source-files.txt"
  log "$app: carried directories (read-only sudo tar, member hashes compared with a hash list taken after it)"
  ok=0
  for n in 1 2 3 4; do
    if src_filestar "$app" >"$d/files.tar.part" && tar_complete "$d/files.tar.part" &&
      tar_hashes "$d/files.tar.part" >"$d/files.sha.part" 2>/dev/null &&
      roots=$(tar_roots "$d/files.tar.part" 2>/dev/null) &&
      list=$(src_fileshashes "$app") &&
      [ "$roots" = "$(sed -n '/^dir /p' <<<"$list")" ] &&
      [ "$(<"$d/files.sha.part")" = "$(sed '/^dir /d' <<<"$list")" ]; then
      ok=1
      break
    fi
    [ "$SOURCE_STOPPED" = 0 ] || break
    log "$app: a carried file read failed or changed during the copy (attempt $n); retrying"
  done
  if [ "$ok" != 1 ]; then
    rm -f "$d/files.tar.part" "$d/files.sha.part"
    die "$app: no consistent carried directories; run dump again"
  fi
  mv "$d/files.tar.part" "$d/files.tar"
  mv "$d/files.sha.part" "$d/files.sha"
  # What stays behind on docker-host, as counts.
  # shellcheck disable=SC2016
  omitted=$(src_framed sudo -n bash -o pipefail -c 'cd "$1" || exit 1
    for e in logs Backups Sentry; do
      if [ -d "$e" ]; then
        files=$(find "$e" -type f | wc -l) && mib=$(du -sm "$e" | cut -f1) || exit 1
        printf "%s files=%s mib=%s\n" "$e" "$files" "$mib" || exit 1
      else
        printf "%s absent\n" "$e" || exit 1
      fi
    done
    bytes=0; if [ -e logs.db ]; then bytes=$(stat -c %s logs.db) || exit 1; fi
    printf "logs.db bytes=%s\n" "$bytes" && printf "%s\n" .complete' _ "$(src_dir "$app")") || die "$app: cannot read omitted-file counts"
  awk 'BEGIN {split("logs Backups Sentry", names)}
      NR <= 3 && $1 == names[NR] && ($0 ~ /^[^ ]+ absent$/ || $0 ~ /^[^ ]+ files=[0-9]+ mib=[0-9]+$/) {next}
      NR == 4 && /^logs\.db bytes=[0-9]+$/ {next}
      {bad=1} END {exit (bad || NR != 4)}' <<<"$omitted" || die "$app: cannot read omitted-file counts"
  sed '/ absent$/d' <<<"$omitted" >"$d/not-carried.txt"
  image=$(dump_docker inspect "$app" --format '{{.Config.Image}}') && [ -n "$image" ] || die "$app: cannot read the source image"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    pkg=$(source_image_tag "$image")
  else
    pkg=$(dump_docker exec "$app" sed -n 's/^PackageVersion=//p' "/app/$app/package_info" | tr -d '\r') &&
      [ -n "$pkg" ] || die "$app: cannot read the source package version"
  fi
  {
    echo "dumped_at=$(date -u +%FT%TZ)"
    echo "image=$image"
    echo "package_version=$pkg"
    echo "attempts=$ATTEMPTS"
    echo "db.tar.sha256=$(sha <"$d/db.tar")"
    echo "files.tar.sha256=$(sha <"$d/files.tar")"
    echo "files.sha.sha256=$(sha <"$d/files.sha")"
    echo "files.count=$(wc -l <"$d/files.sha" | tr -d ' ')"
    echo "files.bytes=$(wc -c <"$d/files.tar" | tr -d ' ')"
    echo "tables=$(grep -c '^count\.' "$d/summary.txt")"
  } >"$d/record.txt"
  chmod 600 "$d"/*
  log "$app: dumped in $(($(now) - t0)) s ($ATTEMPTS database attempt(s)); $(grep -E '^(image|package_version|files.count|files.bytes|tables)=' "$d/record.txt" | sed -E 's/@sha256:([0-9a-f]{12})[0-9a-f]*/@\1/' | tr '\n' ' ')"
}

cmd_dump() {
  local dir=${1:-} app
  [ -n "$dir" ] || usage
  need ssh sqlite3 shasum tar python3
  mkdir -p "$dir"
  chmod 700 "$dir"
  # A default rerun must not leave the marker from an earlier cold dump.
  rm -f -- "$dir/record.txt" || die 'cannot invalidate the previous dump record'
  for app in $APPS; do dump_app "$app" "$dir"; done
}

# Stage all selected app directories together; the root record stamps the transaction.
dump_stopped() {
  local app dir=${1:-}
  set --
  for app in $APPS; do
    port_of "$app" >/dev/null
    set -- "$@" "exited:$app"
  done
  [ "$#" -gt 0 ] || die 'APPS must select at least one app'
  source_dump cmd_dump "$dir" "$@"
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
    kubectl delete pod "$app-restore" -n "$NS" --ignore-not-found --wait=true >/dev/null 2>&1
  done
  log "resuming Flux and starting: $STOPPED"
  flux_resume "$KS"
  for app in $STOPPED; do kubectl scale "deploy/$app" -n "$NS" --replicas=1 >/dev/null; done
  for app in $STOPPED; do timeout 330 kubectl rollout status "deploy/$app" -n "$NS" --timeout=300s >&2; done
}

# vol_hashes <pod>: "sha256  path" of every file under /config, sorted.
vol_hashes() {
  kubectl exec -n "$NS" "$1" -- sh -c 'cd /config && find . -type f -exec sha256sum {} +' | sed 's#  \./#  #' | LC_ALL=C sort
}

restore_app() {
  local app=$1 d=$2/$1 image t0 want
  t0=$(now)
  mkdir -p "$PREP/$app"
  # Ship one self-contained database file: fold the -wal into it on this machine (on the
  # extracted copy only), so no -wal or stale -shm is carried.
  tar -C "$PREP/$app" -xf "$d/db.tar"
  [ -f "$PREP/$app/$app.db-wal" ] || : >"$PREP/$app/$app.db-wal"
  sqlite3 "$PREP/$app/$app.db" 'PRAGMA wal_checkpoint(TRUNCATE);' >/dev/null
  [ "$(sqlite3 "$PREP/$app/$app.db" 'PRAGMA integrity_check;')" = ok ] || die "$app: integrity_check failed after the checkpoint"
  rm -f "$PREP/$app/$app.db-shm" "$PREP/$app/$app.db-wal"
  COPYFILE_DISABLE=1 tar -C "$PREP/$app" -cf "$PREP/$app.tar" "$app.db" config.xml
  want=$({ cat "$d/files.sha"; (cd "$PREP/$app" && shasum -a 256 "$app.db" config.xml); } | LC_ALL=C sort | sha)
  rm -rf "${PREP:?}/$app"
  image=$(kubectl get "deploy/$app" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')
  kubectl delete pod "$app-restore" -n "$NS" --ignore-not-found --wait=true >/dev/null
  kubectl apply -n "$NS" -f - >/dev/null <<EOF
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
        - name: config
          mountPath: /config
  volumes:
    - name: config
      persistentVolumeClaim:
        claimName: $app-config
EOF
  timeout 200 kubectl wait --for=condition=Ready "pod/$app-restore" -n "$NS" --timeout=180s >/dev/null
  kubectl exec -n "$NS" "$app-restore" -- find /config -mindepth 1 -delete
  kubectl exec -i -n "$NS" "$app-restore" -- tar -C /config -o -xf - <"$PREP/$app.tar"
  kubectl exec -i -n "$NS" "$app-restore" -- tar -C /config -o -xf - <"$d/files.tar"
  rm -f "$PREP/$app.tar"
  check "restore.$app.volume-hash-list($(($(wc -l <"$d/files.sha") + 2)) files)" "$want" "$(vol_hashes "$app-restore" | sha)"
  kubectl delete pod "$app-restore" -n "$NS" --wait=true >/dev/null
  log "$app: restored in $(($(now) - t0)) s"
}

cmd_restore() {
  local dir=${1:-} app f
  [ -n "$dir" ] || usage
  for app in $APPS; do
    for f in db.tar files.tar files.sha record.txt summary.txt; do
      [ -f "$dir/$app/$f" ] || die "no complete dump for $app in $dir ($f is missing; run dump first)"
    done
  done
  need kubectl sqlite3 tar shasum
  # Parallel-run guard: the copies hold the originals' indexer and download-client settings.
  refuse_cutover_egress "$NS" restore
  FAILS=0
  for app in $APPS; do
    check "dump.$app.db.tar-sha256" "$(kv db.tar.sha256 "$dir/$app/record.txt")" "$(sha <"$dir/$app/db.tar")"
    check "dump.$app.files.tar-sha256" "$(kv files.tar.sha256 "$dir/$app/record.txt")" "$(sha <"$dir/$app/files.tar")"
  done
  [ "$FAILS" = 0 ] || die "a dump file does not match its record"
  PREP=$(mktemp -d)
  chmod 700 "$PREP"
  trap restore_state EXIT
  log "suspending Flux Kustomization $KS and stopping: $APPS"
  flux_suspend "$KS"
  STOPPED=$APPS
  for app in $APPS; do kubectl scale "deploy/$app" -n "$NS" --replicas=0 >/dev/null; done
  for app in $APPS; do timeout 200 kubectl wait --for=delete pod -l "app.kubernetes.io/name=$app" -n "$NS" --timeout=180s >/dev/null; done
  for app in $APPS; do restore_app "$app" "$dir"; done
  if [ "$FAILS" -gt 0 ]; then die "restore: $FAILS check(s) FAILED"; fi
  log "restore finished; the apps start when the trap scales them back up"
}

# ---------------------------------------------------------------- sample (dev only)
# The dev cluster cannot reach TrueNAS. Its stand-in for the export holds only the apps' root
# folders, EMPTY, plus the download folders. Empty on purpose: each app skips a rescan when a
# root folder is empty ("Rescan will not update ... as a failsafe"), whereas with a partial
# library it would drop the file records of everything it cannot see from its database.
SAMPLE_CLEAN=0
sample_cleanup() {
  trap - EXIT
  set +e
  if [ "$SAMPLE_CLEAN" = 1 ]; then
    timeout 180 kubectl delete namespace "$SAMPLE_NS" --ignore-not-found --wait=true >/dev/null 2>&1
  fi
  [ -z "$PREP" ] || rm -rf "$PREP"
}

# root_folders <dir>: the root folder paths stored in the dumped databases, one per line.
root_folders() (
  local dir=$1 app d
  d=$(mktemp -d)
  trap 'rm -rf "$d"' EXIT
  chmod 700 "$d"
  for app in radarr sonarr lidarr; do
    [ -f "$dir/$app/db.tar" ] || continue
    mkdir "$d/$app"
    tar -C "$d/$app" -xf "$dir/$app/db.tar"
    [ -f "$d/$app/$app.db-wal" ] || : >"$d/$app/$app.db-wal"
    sqlite3 "$d/$app/$app.db" 'select Path from RootFolders'
  done | sed 's#/*$##' | LC_ALL=C sort -u
)

cmd_sample() {
  local dir=${1:-} image n paths
  [ -n "$dir" ] || usage
  need kubectl sqlite3 tar
  kubectl get secret dev-ca -n cert-manager >/dev/null 2>&1 || die "refusing to run: this is not the dev cluster (no dev-ca secret)"
  FAILS=0
  trap sample_cleanup EXIT
  paths=$(root_folders "$dir")
  [ -n "$paths" ] || die "no root folders in the dump"
  [ "$(grep -c -v -E '^/(data|music)(/[A-Za-z0-9._-]+)*$' <<<"$paths" || true)" = 0 ] || die "a root folder is outside /data and /music, or has an unexpected name"
  log "root folders in the dump: $(tr '\n' ' ' <<<"$paths")"
  image=$(kubectl get deploy/radarr -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')
  SAMPLE_CLEAN=1
  timeout 180 kubectl delete namespace "$SAMPLE_NS" --ignore-not-found --wait=true >/dev/null
  # A short-lived privileged namespace: the dev volumes are root-owned hostPaths.
  kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $SAMPLE_NS
  labels:
    pod-security.kubernetes.io/enforce: privileged
EOF
  for n in $(seq 1 30); do kubectl get sa default -n "$SAMPLE_NS" >/dev/null 2>&1 && break; sleep 1; done
  kubectl apply -f - >/dev/null 2>&1 <<EOF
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
        - {name: music, mountPath: /music}
  volumes:
    - name: media
      hostPath: {path: $DEV_MEDIA_HOSTPATH, type: DirectoryOrCreate}
    - name: music
      hostPath: {path: $DEV_MUSIC_HOSTPATH, type: DirectoryOrCreate}
EOF
  timeout 260 kubectl wait --for=condition=Ready pod/sample -n "$SAMPLE_NS" --timeout=240s >/dev/null
  kubectl exec -n "$SAMPLE_NS" sample -- find /data /music -mindepth 1 -delete
  # shellcheck disable=SC2086  # a checked word list of paths
  kubectl exec -n "$SAMPLE_NS" sample -- mkdir -p /data/torrents /data/usenet $paths
  kubectl exec -n "$SAMPLE_NS" sample -- chown -R "$RUN_UID:$RUN_UID" /data /music
  check sample.files-in-the-stand-in 0 "$(kubectl exec -n "$SAMPLE_NS" sample -- sh -c 'find /data /music -type f | wc -l' | tr -d ' ')"
  # shellcheck disable=SC2016,SC2086  # expanded in the pod; a checked word list of paths
  check sample.root-folders-present "$(wc -l <<<"$paths" | tr -d ' ')" "$(kubectl exec -n "$SAMPLE_NS" sample -- sh -c 'n=0; for p in "$@"; do [ -d "$p" ] && n=$((n + 1)); done; echo $n' _ $paths)"
  if [ "$FAILS" -gt 0 ]; then die "sample: $FAILS check(s) FAILED"; fi
  log "sample finished: empty root folders and download folders, owned by $RUN_UID"
}

# ---------------------------------------------------------------- verify
# Tables each app rewrites by itself while it runs: its job queue and schedule, and the
# back-off state of the indexers, download clients and applications it cannot reach before
# cutover. They are reported as INFO; every other table must equal the dump.
VOLATILE="Commands ScheduledTasks DownloadClientStatus IndexerStatus ApplicationStatus NotificationStatus ImportListStatus"

verify_cleanup() {
  trap - EXIT
  set +e
  [ -z "$WORK" ] || rm -rf "$WORK"
}

gw_code() { gw_curl -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || true; }
gw_json() { # <jq filter> <curl args...>
  local f=$1
  shift
  { gw_curl "$@" 2>/dev/null | jq -r "$f" 2>/dev/null; } || true
}
# pod_curl <app> <curl args...>: the HTTP status from the app's own curl (000 = no connection).
pod_curl() { kubectl exec -n "$NS" "deploy/$1" -- curl -s -o /dev/null -m 5 -w '%{http_code}' "${@:2}" 2>/dev/null || true; }

verify_routes() {
  local app=$1 port=$2 backend status egress expected=204 plex_isolated=no
  # Radarr returns NoContent; the same Sonarr test returns an empty JSON object.
  if [ "$app" = sonarr ]; then expected=200; fi
  # SchemaBuilder masks saved credentials. Posting one saved provider to the
  # native test resolves its mask internally without saving any settings.
  # PlexServer.Test attempts plex.tv before its local library GET. Never let
  # that keepalive reach the internet; refuse if the cutover policy is on or
  # the API did not establish its absence. MediaBrowser's test only does a GET.
  if ! egress=$(kubectl get cnp apps-egress-internet -n "$NS" --ignore-not-found -o name 2>/dev/null) || [ -n "$egress" ]; then
    check "$app.routes.plex" "$expected" internet-isolation-not-established
  else
    plex_isolated=yes
  fi
  for backend in plex jellyfin; do
    if [ "$backend" = plex ] && [ "$plex_isolated" != yes ]; then continue; fi
    # shellcheck disable=SC2016  # expanded in the caller pod
    status=$(kubectl exec -n "$NS" "deploy/$app" -- bash -c '
      set -eu
      case $2 in
        plex) impl=PlexServer; port=32400; field=authToken; path=/library/sections ;;
        jellyfin) impl=MediaBrowser; port=8096; field=apiKey; path=/System/Configuration ;;
        *) exit 1 ;;
      esac
      local_key=$(sed -n "s|.*<ApiKey>\([^<]*\)</ApiKey>.*|\1|p" /config/config.xml)
      [ -n "$local_key" ]
      api="http://127.0.0.1:$1/api/v3/notification"
      if ! record=$(printf "X-Api-Key: %s\n" "$local_key" | curl -fsS -m 5 -H @- "$api" |
        jq -ec --arg impl "$impl" --arg host "$2" --argjson port "$port" --arg field "$field" '\''
          [.[] | select(.implementation == $impl and .id > 0) | . as $record
          | (.fields | map({key: .name, value}) | from_entries) as $f
          | select($f.host == $host and $f.port == $port and $f.useSsl == false and ($f.urlBase // "") == "")
          | select($f[$field] == "********") | $record]
          | select(length == 1) | .[0]
        '\''); then
        echo unexpected-target-or-key
        exit 0
      fi
      # Do not invoke the native test if the protected endpoint is unreachable
      # or does not challenge an unauthenticated caller.
      code=$(curl -s -o /dev/null -m 5 -w "%{http_code}" "http://$2:$port$path") || true
      case $code in
        401) ;;
        000|"") echo 000; exit 0 ;;
        *) printf "unexpected-challenge-%s\n" "$code"; exit 0 ;;
      esac
      curl -s -o /dev/null -m 120 -w "%{http_code}" -H @/dev/fd/3 \
        -H "Content-Type: application/json" --data-binary @- "$api/test" \
        3< <(printf "X-Api-Key: %s\n" "$local_key") <<< "$record" || true
    ' _ "$port" "$backend" 2>/dev/null) || status=probe-error
    check "$app.routes.$backend" "$expected" "${status:-probe-error}"
  done
}
sumcount() { sed -n "s/^count\\.$2=//p" "$1"; }
sumsha() { sed -n "s/^sha\\.$2=//p" "$1"; }

pod_dbstate() {
  # shellcheck disable=SC2016,SC2046  # expanded in the pod; db_files is a word list
  kubectl exec -n "$NS" "deploy/$1" -- sh -c 'cd /config && for f in "$@"; do [ -e "$f" ] && stat -c "%n %s %Y" "$f"; done; true' _ $(db_files "$1")
}
# fetch_copy_db <app> <tar>: the copy's database files from the running pod, accepted when
# their size and mtime are the same before and after the stream. Sets COPY_TRIES.
fetch_copy_db() {
  local app=$1 out=$2 before after n
  for n in 1 2 3 4 5 6; do
    COPY_TRIES=$n
    before=$(pod_dbstate "$app")
    # shellcheck disable=SC2016,SC2046
    kubectl exec -n "$NS" "deploy/$app" -- sh -c 'cd /config && l= && for f in "$@"; do [ -e "$f" ] && l="$l $f"; done; tar -cf - $l' _ $(db_files "$app") >"$out" 2>/dev/null
    after=$(pod_dbstate "$app")
    [ "$before" = "$after" ] && return 0
    sleep 3
  done
  return 1
}

# history_trim <dump db tar> <copy db tar>: Prowlarr deletes history older than its retention
# once a day by itself (CleanUpHistoryCommand every 24 h; HistoryCleanupDays, 30 when the Config
# table has no such key; src/NzbDrone.Core/History and Jobs/TaskManager.cs at v3.1.0.5799). So
# its History table is the dump's minus the rows past the retention. Prints the number of copy
# rows that are not in the dump with the same content, and the number of dump rows younger than
# the retention that the copy lacks. The throwaway copies are removed by the subshell's trap.
history_trim() (
  local d
  d=$(mktemp -d)
  trap 'rm -rf "$d"' EXIT
  chmod 700 "$d"
  mkdir "$d/d" "$d/c"
  tar -C "$d/d" -xf "$1"
  tar -C "$d/c" -xf "$2"
  [ -f "$d/d/prowlarr.db-wal" ] || : >"$d/d/prowlarr.db-wal"
  [ -f "$d/c/prowlarr.db-wal" ] || : >"$d/c/prowlarr.db-wal"
  sqlite3 "$d/c/prowlarr.db" "attach '$d/d/prowlarr.db' as d;
    select (select count(*) from main.History b where not exists (select 1 from d.History a where a.Id = b.Id and a.IndexerId is b.IndexerId and a.Date is b.Date and a.Data is b.Data and a.EventType is b.EventType and a.DownloadId is b.DownloadId and a.Successful is b.Successful))
      || ' ' ||
      (select count(*) from d.History a where a.Id not in (select Id from main.History) and substr(a.Date, 1, 19) > datetime('now', '-' || coalesce((select Value from main.Config where lower(Key) = 'historycleanupdays'), 30) || ' days'))" 2>/dev/null || true
)

gw_ping_wait() {
  local n
  for n in $(seq 1 60); do
    [ "$(gw_code "https://$GW_HOST/ping")" = 200 ] && return 0
    sleep 5
  done
  die "the Gateway never answered https://$GW_HOST/ping with 200"
}

verify_app() {
  local app=$1 d=$2/$1 port a u got want bad vol t n line id oip pkg other dsum csum db trimmed
  port=$(port_of "$app")
  a=/api/$(api_of "$app")
  GW_HOST=$app.local.elmurphy.com
  u=https://$GW_HOST
  pkg=$(kv package_version "$d/record.txt")
  dsum="$WORK/$app.dump.sum"
  csum="$WORK/$app.copy.sum"
  echo "## $app"
  check "$app.dump.db.tar-sha256" "$(kv db.tar.sha256 "$d/record.txt")" "$(sha <"$d/db.tar")"
  check "$app.dump.files.tar-sha256" "$(kv files.tar.sha256 "$d/record.txt")" "$(sha <"$d/files.tar")"
  check "$app.dump.files.sha-sha256" "$(kv files.sha.sha256 "$d/record.txt")" "$(sha <"$d/files.sha")"
  got=$(kubectl get "deploy/$app" -n "$NS" -o jsonpath='{.status.readyReplicas}')
  check "$app.ready-replicas" 1 "$got"
  if [ "$got" != 1 ]; then
    echo "INFO $app is not running: its other checks are skipped"
    return 0
  fi
  check "$app.route.accepted-at-current-generation" "True True yes" "$(kubectl get httproute "$app" -n "$NS" -o json | jq -r '. as $r | .status.parents[0].conditions as $c | "\($c[] | select(.type == "Accepted") | .status) \($c[] | select(.type == "ResolvedRefs") | .status) \(if ([$c[].observedGeneration] | min) == $r.metadata.generation then "yes" else "no" end)"')"
  check "$app.persistence.config-is-on-its-claim" yes "$(on_claim "$NS" "deploy/$app" /config "$app-config")"

  echo "# $app: image and the original (docker inspect, and its healthcheck request inside the container)"
  want=$(kv image "$d/record.txt")
  check "$app.image.copy-equals-original-at-dump" "$want" "$(kubectl get "deploy/$app" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')"
  check "$app.image.original-now-equals-dump" "$want" "$(src_get docker inspect "$app" --format '{{.Config.Image}}')"
  if [ "$SOURCE_STOPPED" = 0 ]; then
    check "$app.original-ping" '{"status":"OK"}' "$(src_get docker exec "$app" curl -fsS "http://127.0.0.1:$port/ping" | tr -d ' \n')"
  fi

  echo "# $app: through the Gateway (verified TLS, mode=$MODE); the copy's own API key goes to a mode-600 header file, removed on exit"
  rm -f "$WORK/hdr"
  gw_ping_wait
  check "$app.gw.without-a-key(ping login root api)" "200 200 302 401" "$(gw_code "$u/ping") $(gw_code "$u/login") $(gw_code "$u/") $(gw_code "$u$a/system/status")"
  printf 'X-Api-Key: %s\n' "$(kubectl exec -n "$NS" "deploy/$app" -- sed -n 's:.*<ApiKey>\(.*\)</ApiKey>.*:\1:p' /config/config.xml | tr -d '\r\n')" >"$WORK/hdr"
  sed 's/^X-Api-Key: //' "$WORK/hdr" >"$WORK/keypat"
  check "$app.api-key.length" 32 "$(($(wc -c <"$WORK/keypat") - 1))"
  check "$app.api.status(version package appData)" "${pkg%%-ls*} $pkg /config" "$(gw_json '"\(.version) \(.packageVersion) \(.appData)"' "$u$a/system/status")"
  check "$app.config.xml-sha256" "$(tar -xOf "$d/db.tar" config.xml | sha)" "$(kubectl exec -n "$NS" "deploy/$app" -- cat /config/config.xml | sha)"

  echo "# $app: database, the copy read from the running pod against the dump (both rendered by this machine's sqlite3 in this run)"
  analyze "$app" "$d/db.tar" "$dsum"
  check "$app.db.dump-integrity-and-counts-vs-record" "$(grep -E '^(integrity|count\.)' "$d/summary.txt" | h16)" "$(grep -E '^(integrity|count\.)' "$dsum" | h16)"
  if fetch_copy_db "$app" "$WORK/$app.copy.tar"; then got=yes; else got=no; fi
  check "$app.db.read-with-unchanged-files" yes "$got"
  analyze "$app" "$WORK/$app.copy.tar" "$csum"
  trimmed=
  if [ "$app" = prowlarr ]; then
    trimmed=History
    check "$app.db.history(copy rows not in the dump, dump rows inside the retention missing)" "0 0" "$(history_trim "$d/db.tar" "$WORK/$app.copy.tar")"
  fi
  rm -f "$WORK/$app.copy.tar"
  check "$app.db.integrity_check" ok "$(sed -n 's/^integrity=//p' "$csum")"
  check "$app.db.table-list" "$(grep '^count\.' "$dsum" | cut -d= -f1 | h16)" "$(grep '^count\.' "$csum" | cut -d= -f1 | h16)"
  bad=
  vol=
  n=0
  while read -r t; do
    case " $VOLATILE $trimmed " in
      *" $t "*) vol="$vol $t=$(sumcount "$dsum" "$t")->$(sumcount "$csum" "$t")" ;;
      *)
        n=$((n + 1))
        if [ "$(sumcount "$dsum" "$t") $(sumsha "$dsum" "$t")" != "$(sumcount "$csum" "$t") $(sumsha "$csum" "$t")" ]; then bad="$bad $t"; fi
        ;;
    esac
  done < <(grep '^count\.' "$dsum" | sed 's/^count\.//; s/=.*//')
  check "$app.db.stable-tables-differing($n tables by count and row hash)" "" "${bad# }"
  echo "INFO $app tables the app rewrites by itself (rows dump->copy, read in $COPY_TRIES attempt(s)):$vol"

  echo "# $app: carried files on the volume against the dump's hash list"
  # shellcheck disable=SC2016,SC2086  # expanded in the pod; CARRY_DIRS is a word list
  kubectl exec -n "$NS" "deploy/$app" -- sh -c 'cd /config && for d in "$@"; do [ -d "$d" ] && find "$d" -type f -exec sha256sum {} +; done; true' _ $CARRY_DIRS | LC_ALL=C sort >"$WORK/$app.vol.sha"
  check "$app.files.dumped-missing-or-different($(wc -l <"$d/files.sha" | tr -d ' ') files)" 0 "$(LC_ALL=C comm -23 "$d/files.sha" "$WORK/$app.vol.sha" | wc -l | tr -d ' ')"
  echo "INFO $app carried-directory files the copy added: $(LC_ALL=C comm -13 "$d/files.sha" "$WORK/$app.vol.sha" | wc -l | tr -d ' ')"

  echo "# $app: authenticated API reads on the copy against the dumped database"
  mkdir -p "$WORK/d/$app"
  tar -C "$WORK/d/$app" -xf "$d/db.tar"
  db="$WORK/d/$app/$app.db"
  [ -f "$db-wal" ] || : >"$db-wal"
  case $app in
    radarr)
      check "$app.api.movies(count with-file monitored)" "$(sqlite3 "$db" "select count(*)||' '||coalesce(sum(MovieFileId>0),0)||' '||coalesce(sum(Monitored=1),0) from Movies")" \
        "$(GW_MAX_TIME=120 gw_json '"\(length) \([.[]|select(.hasFile)]|length) \([.[]|select(.monitored)]|length)"' "$u$a/movie")"
      ;;
    sonarr)
      check "$app.api.series(count monitored episodes-with-file)" "$(sqlite3 "$db" "select (select count(*) from Series)||' '||(select count(*) from Series where Monitored=1)||' '||(select count(*) from Episodes where EpisodeFileId>0)")" \
        "$(GW_MAX_TIME=120 gw_json '"\(length) \([.[]|select(.monitored)]|length) \([.[].statistics.episodeFileCount]|add)"' "$u$a/series")"
      ;;
    lidarr)
      check "$app.api.artists(count monitored track-files)" "$(sqlite3 "$db" "select (select count(*) from Artists)||' '||(select count(*) from Artists where Monitored=1)||' '||(select count(*) from TrackFiles)")" \
        "$(GW_MAX_TIME=120 gw_json '"\(length) \([.[]|select(.monitored)]|length) \([.[].statistics.trackFileCount]|add)"' "$u$a/artist")"
      check "$app.api.metadata-profiles" "$(sumcount "$dsum" MetadataProfiles)" "$(gw_json length "$u$a/metadataprofile")"
      ;;
    prowlarr)
      check "$app.api.indexers(count enabled)" "$(sqlite3 "$db" "select count(*)||' '||coalesce(sum(Enable=1),0) from Indexers")" "$(gw_json '"\(length) \([.[]|select(.enable)]|length)"' "$u$a/indexer")"
      check "$app.api.applications" "$(sqlite3 "$db" "select Implementation||'@'||json_extract(Settings,'$.baseUrl') from Applications order by 1" | paste -sd' ' -)" \
        "$(gw_json '[.[]|.implementation+"@"+([.fields[]|select(.name=="baseUrl")|.value][0])]|sort|join(" ")' "$u$a/applications")"
      check "$app.api.counts(notification tag indexerproxy)" "$(sumcount "$dsum" Notifications) $(sumcount "$dsum" Tags) $(sumcount "$dsum" IndexerProxies)" \
        "$(gw_json length "$u$a/notification") $(gw_json length "$u$a/tag") $(gw_json length "$u$a/indexerproxy")"
      ;;
  esac
  if [ "$app" != prowlarr ]; then
    check "$app.api.root-folders(paths, all accessible)" "$(sqlite3 "$db" "select rtrim(Path,'/') from RootFolders order by 1" | paste -sd' ' -) yes" \
      "$(gw_json '([.[].path|sub("/+$";"")]|sort|join(" "))+" "+(if all(.[]; .accessible) then "yes" else "no" end)' "$u$a/rootfolder")"
    check "$app.api.counts(qualityprofile customformat indexer notification tag)" "$(sumcount "$dsum" QualityProfiles) $(sumcount "$dsum" CustomFormats) $(sumcount "$dsum" Indexers) $(sumcount "$dsum" Notifications) $(sumcount "$dsum" Tags)" \
      "$(gw_json length "$u$a/qualityprofile") $(gw_json length "$u$a/customformat") $(gw_json length "$u$a/indexer") $(gw_json length "$u$a/notification") $(gw_json length "$u$a/tag")"
    check "$app.api.indexer-hosts" "$(sqlite3 "$db" "select json_extract(Settings,'$.baseUrl') from Indexers" | sed -E 's#^(https?://[^/]+).*#\1#' | LC_ALL=C sort -u | paste -sd' ' -)" \
      "$(gw_json '[.[]|[.fields[]|select(.name=="baseUrl")|.value][0]|sub("^(?<h>https?://[^/]+).*";"\(.h)")]|unique|join(" ")' "$u$a/indexer")"
    check "$app.api.download-clients" "$(sqlite3 "$db" "select Implementation||'@'||json_extract(Settings,'$.host')||':'||json_extract(Settings,'$.port') from DownloadClients order by 1" | paste -sd' ' -)" \
      "$(gw_json '[.[]|.implementation+"@"+([.fields[]|select(.name=="host")|.value][0])+":"+([.fields[]|select(.name=="port")|.value][0]|tostring)]|sort|join(" ")' "$u$a/downloadclient")"
    line=$(grep -m1 -E '  MediaCover/[0-9]+/poster\.jpg$' "$d/files.sha" || true)
    if [ -n "$line" ]; then
      id=$(cut -d/ -f2 <<<"${line#*  }")
      if [ "$app" = lidarr ]; then t="$u$a/mediacover/artist/$id/poster.jpg"; else t="$u$a/mediacover/$id/poster.jpg"; fi
      check "$app.api.one-poster-equals-the-dump" "200 ${line:0:16}" "$(gw_code "$t") $({ gw_curl "$t" 2>/dev/null || true; } | h16)"
    else
      echo "INFO $app: no poster in the dump to fetch"
    fi
  fi
  echo "INFO $app health checks reported by the copy (source:type): $(gw_json '[.[]|.source+":"+.type]|sort|join(" ")' "$u$a/health")"
  rm -rf "${WORK:?}/d/$app" "$WORK/hdr"

  echo "# $app: what the pod can reach (its own curl; 000 = no connection)"
  if [ "$app" = prowlarr ]; then
    check "$app.net.to-radarr-sonarr-lidarr" "200 200 200" "$(pod_curl "$app" http://radarr:7878/ping) $(pod_curl "$app" http://sonarr:8989/ping) $(pod_curl "$app" http://lidarr:8686/ping)"
  else
    check "$app.net.to-prowlarr" 200 "$(pod_curl "$app" http://prowlarr:9696/ping)"
    other=radarr
    [ "$app" != radarr ] || other=sonarr
    check "$app.net.to-$other-is-blocked" 000 "$(pod_curl "$app" "http://$other:$(port_of "$other")/ping")"
  fi
  check "$app.net.to-the-internet-is-blocked" 000 "$(pod_curl "$app" https://1.1.1.1/)"
  check "$app.net.to-the-api-server-is-blocked" 000 "$(pod_curl "$app" -k https://kubernetes.default.svc/version)"
  oip=$({ kubectl exec -n "$NS" "deploy/$app" -- getent hosts "$GW_HOST" 2>/dev/null || true; } | awk '{ print $1; exit }')
  if [ -n "$oip" ] && [ "$oip" != "$GW_IP" ]; then
    check "$app.net.to-the-original-by-its-dns-address-is-blocked" 000 "$(pod_curl "$app" -k --resolve "$GW_HOST:443:$oip" "https://$GW_HOST/ping")"
  else
    echo "INFO $GW_HOST resolves to the Gateway or not at all from the pod: no original to stay away from"
  fi
  if [ "${VERIFY_ROUTES:-0}" = 1 ] && [[ $app == radarr || $app == sonarr ]]; then
    verify_routes "$app" "$port"
  fi
  # shellcheck disable=SC2016  # expanded in the pod
  echo "INFO $app before cutover: mounts $(kubectl get "deploy/$app" -n "$NS" -o jsonpath='{range .spec.template.spec.containers[0].volumeMounts[*]}{.name}:readOnly={.readOnly} {end}'); names $(kubectl exec -n "$NS" "deploy/$app" -- sh -c 'for h in qbittorrent sabnzbd plex jellyfin; do if getent hosts $h >/dev/null 2>&1; then printf "%s=resolves " $h; else printf "%s=unresolved " $h; fi; done' 2>/dev/null || true)"

  check "$app.log.api-key-in-the-pod-log" 0 "$(kubectl logs -n "$NS" "deploy/$app" --tail=-1 2>/dev/null | grep -c -F -f "$WORK/keypat" || true)"
  rm -f "$WORK/keypat" "$dsum" "$csum" "$WORK/$app.vol.sha"
}

cmd_verify() {
  local dir=${1:-} app f t0
  [ -n "$dir" ] || usage
  for app in $APPS; do
    for f in db.tar files.tar files.sha record.txt summary.txt; do
      [ -f "$dir/$app/$f" ] || die "no complete dump for $app in $dir ($f is missing; run dump first)"
    done
  done
  need kubectl ssh jq shasum sqlite3 tar awk
  FAILS=0
  if [ "$SOURCE_STOPPED" = 1 ]; then
    for app in $APPS; do source_check_exited "$app"; done
  fi
  t0=$(now)
  gw_setup radarr.local.elmurphy.com
  trap verify_cleanup EXIT
  echo "flux Kustomization $KS spec.suspend=$(kubectl get ks "$KS" -n flux-system -o jsonpath='{.spec.suspend}')"
  check namespace.pod-security-enforce restricted "$(kubectl get ns "$NS" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')"
  echo "INFO before cutover: cutover egress policies applied in $NS: $(kubectl get ciliumnetworkpolicy -n "$NS" -o name | grep -c egress-internet || true)"
  for app in $APPS; do verify_app "$app" "$dir"; done
  echo "INFO working set (MiB, kubelet summary API): $(kubectl get --raw "/api/v1/nodes/$(kubectl get pod -n "$NS" -o jsonpath='{.items[0].spec.nodeName}')/proxy/stats/summary" | jq -r --arg ns "$NS" '[.pods[] | select(.podRef.namespace == $ns) | "\(.podRef.name | sub("-[0-9a-f]{8,10}-[a-z0-9]{5}$"; "")): \(.memory.workingSetBytes / 1048576 | floor)"] | join(", ")')"
  echo "verify took $(($(now) - t0)) s"
  if [ "$FAILS" -gt 0 ]; then echo "RESULT: $FAILS check(s) FAILED"; exit 1; fi
  echo "RESULT: all checks passed"
}

case "${1:-}" in
  dump)
    shift
    source_validate_mode
    if [ "$SOURCE_STOPPED" = 1 ]; then dump_stopped "$@"; else cmd_dump "$@"; fi
    ;;
  restore) shift; cmd_restore "$@" ;;
  sample) shift; cmd_sample "$@" ;;
  verify) shift; source_verify cmd_verify "$@" ;;
  *) usage ;;
esac
