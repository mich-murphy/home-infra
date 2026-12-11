#!/usr/bin/env bash
# Seerr migration: copy settings.json and the SQLite database from docker-host
# (read-only), restore them into the cluster KUBECONFIG points at, and verify.
#
#   MIGRATE_SOURCE_HOST=user@host seerr.sh dump <dir>
#   seerr.sh restore <dir>
#   MIGRATE_SOURCE_HOST=user@host seerr.sh verify <dir>
#   VERIFY_ROUTES=1 (verify) checks the saved Plex, Radarr and Sonarr routes.
#
# What is copied: settings.json and db/db.sqlite3 with its -wal and -shm, in one
# `sudo tar` stream. Left out, on purpose:
#   logs/            run logs of the original, nothing reads them back
#   .cache .config .yarn   npm/yarn caches the image recreates on demand
#   DOCKER           an empty marker from an old image; Seerr reads its presence as
#                    "no volume mounted" (dist/utils/appDataVolume.js), so copying
#                    it would make the copy warn
#   settings.old.json, settings.json.bak-*   the app's and an operator's backups
#                    of earlier settings; the live settings.json is the state
#
# Consistency: the database is in WAL mode, so database, -wal and -shm are one
# unit (https://www.sqlite.org/wal.html). settings.json is rewritten by the
# original's scheduler. dump records size, mtime and SHA-256 of all four files
# before and after the stream and retries until they are identical, then checks
# that the files in the tar have the hashes the source side reported, then runs
# PRAGMA integrity_check on a laptop copy. Nothing is written on the source and
# nothing is stopped; the only commands there are stat, sha256sum, tar (all
# reads), `docker inspect --format` and one unauthenticated GET of
# /api/v1/status through `docker exec ... wget`.
#
# The copy is compared by table: counts for every table, content hashes for
# every table except DRIFT (tables the app's own session handling changes).
# Hashes are never carried between runs: verify rebuilds the expected hashes
# from the dumped files in the same run and ties those files to the dump-time
# record by file SHA-256 and by counts.
# SOURCE_STOPPED=1: stop seerr, do not remove it; use for dump and verify.
# HOLD_AVAILABILITY=1 (default): on the copy only, defer Media Availability Sync
# to a far-future one-shot date. Offline Sonarr/Plex can leave the season maps
# empty, causing Seerr v3.5.2 to mark seasons deleted and update their requests.
# Do not run the job manually or edit its schedule during the parallel run.
# At cutover, cold-dump the original, restore and verify with HOLD_AVAILABILITY=0
# while the copy is still isolated, then open the needed routes and egress.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
# shellcheck source-path=SCRIPTDIR
. "$HERE/lib.sh"

NS=seerr
KS=seerr
DEPLOY=seerr
PVC=config
HELPER=seerr-restore
FQDN=seerr.local.elmurphy.com
SRC_DATA=/var/lib/docker/volumes/seerr-data/_data
SRC_CONTAINER=seerr
FILES="settings.json db/db.sqlite3 db/db.sqlite3-wal db/db.sqlite3-shm"
DRIFT="session"
HOLD_AVAILABILITY=${HOLD_AVAILABILITY:-1}
# Seerr v3.5.2 server/job/schedule.ts passes this setting to node-schedule 2.1.1.
# A future ISO date gives a real Job (cancel/nextInvocation still work), unlike
# an invalid or impossible cron expression, which returns a null Job.
AVAILABILITY_HOLD_DATE=2099-01-01T00:00:00.000Z
SVC_FIELDS='{hostname,port,useSsl,is4k,isDefault,syncEnabled,preventSearch}'

usage() { die "usage: $0 dump <dir> | restore <dir> | verify <dir>"; }
h16() { shasum -a 256 | cut -c1-16; }

validate_hold() {
  case $HOLD_AVAILABILITY in
    0) ;;
    1) [[ $(date -u +%Y) < ${AVAILABILITY_HOLD_DATE:0:4} ]] || die 'availability hold date has arrived' ;;
    *) die 'HOLD_AVAILABILITY must be 0 or 1' ;;
  esac
}

held_settings() {
  jq -e --arg date "$AVAILABILITY_HOLD_DATE" '
    if (.jobs["availability-sync"].schedule | type) != "string" then
      error("missing availability schedule")
    else .jobs["availability-sync"].schedule = $date end' "$1" 2>/dev/null
}

# Size, mtime and SHA-256 of the four files on the source. Reads only.
# shellcheck disable=SC2016  # expanded by the remote shell
src_state() {
  local stopped=$SOURCE_STOPPED
  # The surrounding consistency loop retries the entire state/tar/state read.
  SOURCE_STOPPED=1 src_framed sudo -n sh -c 'cd "$1" || exit; for f in settings.json db/db.sqlite3 db/db.sqlite3-wal db/db.sqlite3-shm; do
    if [ "$2" = 1 ] && [ ! -e "$f" ]; then
      case "$f" in *-wal|*-shm) continue;; esac
    fi
    size=$(stat -c %s "$f") && mtime=$(stat -c %.9Y "$f") && sum=$(sha256sum <"$f") || exit 1
    printf "%s %s %s %s\n" "$f" "$size" "$mtime" "${sum%% *}" || exit 1
  done
  printf "%s\n" .complete' _ "$SRC_DATA" "$stopped"
}

# The four files as one tar stream on stdout (read-only sudo tar).
src_tar() {
  if [ "$SOURCE_STOPPED" = 1 ]; then
    source_sqlite_files tar "$SRC_DATA" settings.json db/db.sqlite3 db/db.sqlite3-wal db/db.sqlite3-shm
    return
  fi
  # shellcheck disable=SC2086  # FILES is a word list
  src_run sudo -n tar -C "$SRC_DATA" -cf - $FILES
}

# stream_consistent <out.tar> <attempts>: stream until the files were identical
# before and after. Sets STATE (the before state) and ATTEMPTS.
stream_consistent() {
  local out=$1 max=$2 before after
  ATTEMPTS=0
  while [ "$ATTEMPTS" -lt "$max" ]; do
    ATTEMPTS=$((ATTEMPTS + 1))
    log "attempt $ATTEMPTS: recording size, mtime and checksum of settings.json, the database, -wal and -shm"
    # A conditional caller disables errexit in this function.
    if before=$(src_state) && [ -n "$before" ]; then
      log "streaming with sudo tar (read-only)"
      if src_tar >"$out.part" 2>/dev/null && tar_complete "$out.part" 2>/dev/null &&
        after=$(src_state) && [ -n "$after" ] && [ "$before" = "$after" ]; then
        mv "$out.part" "$out" || break
        STATE=$before
        return 0
      fi
    fi
    [ "$SOURCE_STOPPED" = 0 ] || break
    log "a source read failed or a file changed during the copy; retrying"
    sleep 2
  done
  rm -f "$out.part"
  return 1
}

# analyze_dir <dir> <out>: file.<path>=sha256 of the files as extracted (before
# SQLite touches them), integrity=, count.<table>= for every table, sha.<table>=
# content hash for every table not in DRIFT. The -shm is removed first: SQLite
# rebuilds the wal-index from the -wal.
analyze_dir() {
  local d=$1 out=$2 f t db=$1/db/db.sqlite3
  : >"$out"
  for f in $FILES; do
    if [ -f "$d/$f" ]; then echo "file.$f=$(shasum -a 256 <"$d/$f" | cut -c1-64)" >>"$out"; fi
  done
  rm -f "$d/db/db.sqlite3-shm"
  echo "integrity=$(sqlite3 "$db" 'PRAGMA integrity_check;' 2>&1 | tr '\n' ' ' | sed 's/ $//')" >>"$out"
  for t in $(sqlite3 "$db" "select name from sqlite_master where type='table' and name not like 'sqlite_%' order by 1"); do
    echo "count.$t=$(sqlite3 "$db" "select count(*) from \"$t\"")" >>"$out"
    case " $DRIFT " in
      *" $t "*) ;;
      *) echo "sha.$t=$(sqlite3 "$db" "select * from \"$t\"" | LC_ALL=C sort | h16)" >>"$out" ;;
    esac
  done
}

# kv <key> <file>: the value of key=value, without echoing anything else.
kv() { awk -F= -v k="$1" '$1 == k { print substr($0, length(k) + 2) }' "$2"; }

cmd_dump() (
  local dest=${1:-} dir d f sha max=10
  [ -n "$dest" ] || usage
  need ssh sqlite3 shasum tar jq awk python3
  umask 077
  mkdir -p "$dest"
  chmod 700 "$dest"
  dir=$(mktemp -d "$dest/.seerr.XXXXXX")
  trap 'rm -rf -- "$dir"' EXIT
  [ "$SOURCE_STOPPED" = 0 ] || max=1
  stream_consistent "$dir/data.tar" "$max" || die "could not read a consistent source archive ($ATTEMPTS attempts)"
  d=$(mktemp -d "$dir/.files.XXXXXX")
  tar -C "$d" -xf "$dir/data.tar"
  [ -s "$d/settings.json" ] && [ -s "$d/db/db.sqlite3" ] || die 'archive is missing required Seerr data'
  analyze_dir "$d" "$dir/summary.txt"
  # The stream must hold the mandatory source state and match its checksums.
  for f in settings.json db/db.sqlite3; do
    awk -v f="$f" '$1 == f && NF == 4 && length($4) == 64 { ok++ } END { exit ok != 1 }' <<<"$STATE" ||
      die 'incomplete source state'
  done
  while read -r f _ _ sha; do
    [ "$(kv "file.$f" "$dir/summary.txt")" = "$sha" ] || die "the file $f in the stream differs from the checksum the source reported"
  done <<<"$STATE"
  printf '%s\n' "$STATE" | awk '{ print $1 " size=" $2 " mtime=" $3 " sha256=" $4 }' >"$dir/source-files.txt"
  {
    echo "settings.radarr=$(jq '.radarr | length' "$d/settings.json")"
    echo "settings.sonarr=$(jq '.sonarr | length' "$d/settings.json")"
    echo "settings.jobs=$(jq '.jobs | length' "$d/settings.json")"
  } >>"$dir/summary.txt"
  echo "attempts=$ATTEMPTS" >"$dir/dump-attempts.txt"
  date -u +%Y-%m-%dT%H:%M:%SZ >"$dir/dumped-at.txt"
  chmod 600 "$dir"/*.txt
  if [ "$SOURCE_STOPPED" = 1 ]; then
    grep -qx 'integrity=ok' "$dir/summary.txt" || die 'integrity_check on the archived database did not say ok'
    log "cold files matched before and after the stream ($ATTEMPTS attempt(s))"
  else
    log "dump consistent after $ATTEMPTS attempt(s): the four files were identical before and after the stream. Recorded:"
    cat "$dir/source-files.txt"
  fi
  grep -E '^(integrity|count\.|settings\.)' "$dir/summary.txt"
  grep -qx 'integrity=ok' "$dir/summary.txt" || die "integrity_check on the copy did not say ok"
  mv -- "$dir"/* "$dest/"
)

RESTORE_REPLICAS=1
# PREP: the extracted copy restore works on (personal data); removed by every exit path.
PREP=
restore_state() {
  log "removing the helper pod, resuming Flux and scaling Seerr to $RESTORE_REPLICAS"
  kubectl delete pod "$HELPER" -n "$NS" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  flux_resume "$KS" || true
  kubectl scale "deploy/$DEPLOY" -n "$NS" --replicas="$RESTORE_REPLICAS" >/dev/null || true
  kubectl rollout status "deploy/$DEPLOY" -n "$NS" --timeout=300s >&2 || true
  [ -z "${PREP:-}" ] || rm -rf "$PREP"
}

cmd_restore() {
  local dir=${1:-} image want_s want_d got_s got_d n ok=0
  [ -f "$dir/data.tar" ] || die "no $dir/data.tar (run dump first)"
  validate_hold
  need kubectl sqlite3 tar shasum jq
  refuse_cutover_egress "$NS" restore
  PREP=$(mktemp -d)
  trap 'rm -rf "$PREP"' EXIT
  chmod 700 "$PREP"
  RESTORE_REPLICAS=$(kubectl get "deploy/$DEPLOY" -n "$NS" -o jsonpath='{.spec.replicas}')
  RESTORE_REPLICAS=${RESTORE_REPLICAS:-1}
  [ "$RESTORE_REPLICAS" -gt 0 ] || RESTORE_REPLICAS=1
  image=$(kubectl get "deploy/$DEPLOY" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')
  trap restore_state EXIT

  # Fold the -wal into the database on this laptop copy and drop the -wal and
  # -shm: one self-contained file is what the app opens and recreates its -wal
  # from. Same rows, so the content hashes in verify are unaffected.
  mkdir -p "$PREP/in"
  tar -C "$PREP/in" -xf "$dir/data.tar"
  if [ "$HOLD_AVAILABILITY" = 1 ]; then
    held_settings "$PREP/in/settings.json" >"$PREP/held.json" || die 'cannot hold the availability schedule'
    mv "$PREP/held.json" "$PREP/in/settings.json"
    log 'deferred Media Availability Sync on the copy (HOLD_AVAILABILITY=1)'
  fi
  rm -f "$PREP/in/db/db.sqlite3-shm"
  sqlite3 "$PREP/in/db/db.sqlite3" 'PRAGMA wal_checkpoint(TRUNCATE);' >/dev/null
  [ "$(sqlite3 "$PREP/in/db/db.sqlite3" 'PRAGMA integrity_check;')" = ok ] || die "integrity_check failed on the copy before restore"
  rm -f "$PREP/in/db/db.sqlite3-wal" "$PREP/in/db/db.sqlite3-shm"
  chmod 600 "$PREP/in/settings.json" "$PREP/in/db/db.sqlite3"
  (cd "$PREP/in" && COPYFILE_DISABLE=1 tar -cf "$PREP/prepared.tar" settings.json db)
  want_s=$(shasum -a 256 <"$PREP/in/settings.json" | cut -c1-64)
  want_d=$(shasum -a 256 <"$PREP/in/db/db.sqlite3" | cut -c1-64)

  log "suspending Flux Kustomization $KS and stopping Seerr"
  flux_suspend "$KS"
  kubectl scale "deploy/$DEPLOY" -n "$NS" --replicas=0 >/dev/null
  kubectl wait --for=delete pod -l app.kubernetes.io/name=seerr -n "$NS" --timeout=120s >/dev/null
  kubectl delete pod "$HELPER" -n "$NS" --ignore-not-found --wait=true >/dev/null
  log "starting a helper pod on the config volume (same image, user 1000:1000, restricted)"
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
      resources:
        requests:
          cpu: 10m
          memory: 16Mi
        limits:
          memory: 128Mi
      volumeMounts:
        - name: config
          mountPath: /app/config
  volumes:
    - name: config
      persistentVolumeClaim:
        claimName: $PVC
EOF
  kubectl wait --for=condition=Ready "pod/$HELPER" -n "$NS" --timeout=180s >/dev/null
  for n in 1 2 3 4; do
    log "emptying the volume, then unpacking the copy (attempt $n; replaces any earlier restore)"
    kubectl exec -n "$NS" "$HELPER" -- find /app/config -mindepth 1 -delete
    kubectl exec -i -n "$NS" "$HELPER" -- tar -C /app/config --no-same-owner -xf - <"$PREP/prepared.tar" 2>/dev/null || true
    got_s=$(kubectl exec -n "$NS" "$HELPER" -- sha256sum /app/config/settings.json 2>/dev/null | cut -c1-64 || true)
    got_d=$(kubectl exec -n "$NS" "$HELPER" -- sha256sum /app/config/db/db.sqlite3 2>/dev/null | cut -c1-64 || true)
    if [ "$got_s" = "$want_s" ] && [ "$got_d" = "$want_d" ]; then ok=1; break; fi
  done
  check restore.settings.json-sha256 "${want_s:0:16}" "${got_s:0:16}"
  check restore.db.sqlite3-sha256 "${want_d:0:16}" "${got_d:0:16}"
  [ "$ok" -eq 1 ] || die "the files on the volume differ from the ones sent"
  # shellcheck disable=SC2016  # expanded inside the container
  kubectl exec -n "$NS" "$HELPER" -- sh -c 'find /app/config -mindepth 1 | sort | while read -r p; do ls -lnd "$p"; done | awk "{print \$1, \$3\":\"\$4, \$5, \$9}"'
  log "restore finished; Seerr starts when the trap scales it back up"
}

pod_name() { kubectl get pod -n "$NS" -l app.kubernetes.io/name=seerr --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}'; }

# Size, mtime and SHA-256 prefix of settings.json and the database files in the
# pod, without the -shm (readers change it without changing the data).
# shellcheck disable=SC2016  # expanded inside the pod
pod_state() {
  kubectl exec -n "$NS" "$1" -- sh -c 'cd /app/config && for f in settings.json db/*; do case $f in *-shm) continue;; esac; printf "%s %s %s %s\n" "$f" "$(stat -c %s "$f")" "$(stat -c %Y "$f")" "$(sha256sum <"$f" | cut -c1-16)"; done'
}

# pod_copy <pod> <dir>: a consistent copy of the pod's files into <dir>
# (state identical before and after the read; retried).
pod_copy() {
  local pod=$1 d=$2 n before after
  for n in 1 2 3 4 5; do
    before=$(pod_state "$pod")
    kubectl exec -n "$NS" "$pod" -- tar -C /app/config -cf - settings.json db >"$WORK/pod.tar"
    after=$(pod_state "$pod")
    if [ "$before" = "$after" ]; then
      rm -rf "$d"
      mkdir -p "$d"
      tar -C "$d" -xf "$WORK/pod.tar"
      return 0
    fi
    log "the pod's files changed while read; retrying"
    sleep 2
  done
  return 1
}

verify_cleanup() {
  [ -z "${SPID:-}" ] || kill "$SPID" 2>/dev/null || true
  [ -z "$WORK" ] || rm -rf "$WORK"
}

# fetch_status <out>: GET /api/v1/status through the Gateway. With egress off
# the endpoint waits for its GitHub release check to fail, which takes minutes.
fetch_status() {
  local n
  for n in 1 2 3; do
    GW_MAX_TIME=400 gw_curl -f "https://$FQDN/api/v1/status" >"$1" 2>"$1.err" && return 0
    sleep 5
  done
  return 1
}

gw_code() { gw_curl -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || echo 000; }

verify_routes() {
  local pod=$1 backend statuses
  for backend in plex radarr sonarr; do
    # The Plex settings test changes settings. Use the scanner's admin token
    # for a direct library listing instead. The arr tests start with system/status.
    # No redirect or non-Compose destination can receive a stored credential.
    # shellcheck disable=SC2016  # expanded by Node inside the caller pod
    statuses=$(kubectl exec -n "$NS" "$pod" -- node --no-warnings -e '
const settings = require("/app/config/settings.json");
const backend = process.argv[1];
const ports = { plex: 32400, radarr: 7878, sonarr: 8989 };
async function probe() {
  const plex = backend === "plex";
  const rows = plex ? [settings.plex] : settings[backend];
  if (!rows.length) return "missing";
  const codes = [];
  for (const row of rows) {
    if ((plex ? row.ip : row.hostname) !== backend || row.port !== ports[backend] || row.useSsl || row.baseUrl) {
      codes.push("unexpected-target");
      continue;
    }
    let key = row.apiKey;
    if (plex) {
      const { DatabaseSync } = require("node:sqlite");
      const db = new DatabaseSync("/app/config/db/db.sqlite3", { readOnly: true });
      key = db.prepare("SELECT plexToken FROM user WHERE id = 1").get()?.plexToken;
      db.close();
    }
    if (!key) { codes.push("missing-key"); continue; }
    try {
      const path = plex ? "/library/sections" : "/api/v3/system/status";
      const response = await fetch(`http://${backend}:${row.port}${path}`, {
        headers: { [plex ? "X-Plex-Token" : "X-Api-Key"]: key },
        redirect: "manual", signal: AbortSignal.timeout(5000),
      });
      codes.push(String(response.status));
      if (response.body) await response.body.cancel();
    } catch { codes.push("000"); }
  }
  return codes.every(code => code === "200") ? "200" : [...new Set(codes)].join(",");
}
probe().then(console.log).catch(() => console.log("probe-error"));' "$backend" 2>/dev/null) || statuses=probe-error
    check "seerr.routes.$backend" 200 "$statuses"
  done
}

# Resolve before starting the TCP timer; DNS failures and refused connections are errors.
probe_egress() {
  timeout 20 kubectl exec -n "$NS" "$1" -c seerr -- node -e '
    const dns = require("node:dns");
    const net = require("node:net");
    dns.lookup(process.argv[1], {family: 4}, (err, address) => {
      if (err) { console.log("error"); return; }
      const socket = net.createConnection({host: address, port: Number(process.argv[2])});
      function finish(result) { socket.destroy(); console.log(result); }
      socket.once("connect", () => finish("open"));
      socket.once("error", () => finish("error"));
      socket.setTimeout(3000, () => finish("closed"));
    });' "$2" "$3" </dev/null 2>/dev/null || echo error
}

verify_exit() {
  local rc=$1
  verify_cleanup
  [ "$reported" = 1 ] || echo 'RESULT: verify aborted'
  exit "$rc"
}

cmd_verify() (
  reported=0
  trap 'verify_exit "$?"' EXIT
  local dir=${1:-} pod k exp act t f src_ver dst_ver rc sec expected_settings
  validate_hold
  [ -f "$dir/summary.txt" ] || die "no $dir/summary.txt (run dump first)"
  [ -f "$dir/data.tar" ] || die "no $dir/data.tar (run dump first)"
  need kubectl ssh jq shasum curl base64 sqlite3 awk tar python3
  gw_setup "$FQDN"
  SPID=

  log "waiting for the rollout, then for the Gateway to answer"
  kubectl rollout status "deploy/$DEPLOY" -n "$NS" --timeout=300s >&2
  for _ in $(seq 1 36); do
    [ "$(gw_code "https://$FQDN/api/v1/settings/public")" = 200 ] && break
    sleep 5
  done
  pod=$(pod_name)
  fetch_status "$WORK/status.json" &
  SPID=$!

  echo "# the dump files: recomputed from data.tar in this run, tied to the dump-time record ($(cat "$dir/dumped-at.txt"))"
  mkdir -p "$WORK/dump"
  tar -C "$WORK/dump" -xf "$dir/data.tar"
  analyze_dir "$WORK/dump" "$WORK/expected.txt"
  check dump.integrity_check "ok" "$(kv integrity "$WORK/expected.txt")"
  for f in $FILES; do
    exp=$(awk -v f="$f" '$1 == f { sub(/^sha256=/, "", $4); print $4 }' "$dir/source-files.txt")
    check "dump.file-sha256.$f" "${exp:0:16}" "$(kv "file.$f" "$WORK/expected.txt" | cut -c1-16)"
  done
  while IFS='=' read -r k exp; do
    case $k in count.* | settings.*) ;; *) continue ;; esac
    case $k in
      settings.*) act=$(jq ".${k#settings.} | length" "$WORK/dump/settings.json") ;;
      *) act=$(kv "$k" "$WORK/expected.txt") ;;
    esac
    check "dump.$k" "$exp" "$act"
  done <"$dir/summary.txt"

  echo "# version: original (docker exec wget, unauthenticated GET) and the image"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    source_check_exited "$SRC_CONTAINER"
    src_ver=$(source_image_tag "$(source_image "$SRC_CONTAINER")")
    src_ver=${src_ver#v}
  else
    src_ver=$(src_run docker exec "$SRC_CONTAINER" wget -qO- http://127.0.0.1:5055/api/v1/status 2>/dev/null | jq -r '.version' 2>/dev/null || echo unreadable)
  fi
  check version.image "$(src_run docker inspect "$SRC_CONTAINER" --format '{{.Config.Image}}')" "$(kubectl get pod "$pod" -n "$NS" -o jsonpath='{.spec.containers[0].image}')"

  echo "# the copy's files, read from the running pod (state identical before and after)"
  pod_copy "$pod" "$WORK/pod" || die "could not read a consistent copy from the pod"
  analyze_dir "$WORK/pod" "$WORK/copy.txt"
  check db.integrity_check "$(kv integrity "$WORK/expected.txt")" "$(kv integrity "$WORK/copy.txt")"
  while read -r k; do
    exp=$(kv "$k" "$WORK/expected.txt")
    act=$(kv "$k" "$WORK/copy.txt")
    t=${k#*.}
    case $k in
      sha.*) check "db.$k(content)" "$exp" "$act" ;;
      count.*)
        case " $DRIFT " in
          *" $t "*) printf 'INFO %-34s dump=%s copy=%s (session rows: the app expires and creates sessions)\n' "db.$k" "$exp" "$act" ;;
          *) check "db.$k" "$exp" "$act" ;;
        esac ;;
    esac
  done < <(awk -F= '$1 ~ /^(count|sha)\./ { print $1 }' "$WORK/expected.txt")

  echo "# settings.json: canonical JSON (jq -S) of the dump, as restored, against the copy"
  expected_settings=$WORK/dump/settings.json
  if [ "$HOLD_AVAILABILITY" = 1 ]; then
    expected_settings=$WORK/held.json
    held_settings "$WORK/dump/settings.json" >"$expected_settings" || die 'cannot compute held settings'
  fi
  exp=$(jq -S -c . "$expected_settings" | h16)
  act=$(jq -S -c . "$WORK/pod/settings.json" | h16)
  check settings.json.canonical-sha256 "$exp" "$act"
  if [ "$exp" != "$act" ]; then
    # Names of the differing paths only; values are never printed.
    for f in dump pod; do
      if [ "$f" = dump ]; then t=$expected_settings; else t=$WORK/pod/settings.json; fi
      jq -r 'paths(scalars) as $p | ($p | map(tostring) | join(".")) + "\t" + (getpath($p) | tojson)' "$t" 2>/dev/null | LC_ALL=C sort >"$WORK/$f.paths" || true
    done
    echo "INFO settings.json paths removed: $(awk -F'\t' 'NR == FNR { a[$1] = $2; next } !($1 in a) { print $1 }' "$WORK/pod.paths" "$WORK/dump.paths" | tr '\n' ' ')"
    echo "INFO settings.json paths added:   $(awk -F'\t' 'NR == FNR { a[$1] = $2; next } !($1 in a) { print $1 }' "$WORK/dump.paths" "$WORK/pod.paths" | tr '\n' ' ')"
    echo "INFO settings.json paths changed: $(awk -F'\t' 'NR == FNR { a[$1] = $2; next } ($1 in a) && a[$1] != $2 { print $1 }' "$WORK/dump.paths" "$WORK/pod.paths" | tr '\n' ' ')"
  fi

  echo "# the original's live values, for context (a fresh consistent copy of its files; requests may have arrived)"
  if stream_consistent "$WORK/live.tar" 5 2>/dev/null; then
    mkdir -p "$WORK/live"
    tar -C "$WORK/live" -xf "$WORK/live.tar"
    analyze_dir "$WORK/live" "$WORK/live.txt"
    for k in count.media_request count.user count.media count.season count.season_request count.issue; do
      printf 'INFO live original %-26s dump=%s now=%s\n' "$k" "$(kv "$k" "$dir/summary.txt")" "$(kv "$k" "$WORK/live.txt")"
    done
    while read -r k; do
      [ "$(kv "$k" "$WORK/expected.txt")" = "$(kv "$k" "$WORK/live.txt")" ] || echo "INFO the original's ${k#sha.} table differs from the dump (changed since the dump)"
    done < <(awk -F= '$1 ~ /^sha\./ { print $1 }' "$WORK/expected.txt")
    [ "$(jq -S -c . "$WORK/live/settings.json" | h16)" = "$(jq -S -c . "$WORK/dump/settings.json" | h16)" ] || echo "INFO the original's settings.json differs from the dump (the original rewrites it every five minutes)"
  else
    check seerr.live-copy consistent unavailable
  fi

  echo "# through the Gateway (verified TLS, mode=$MODE)"
  check gw.settings-public "200" "$(gw_code "https://$FQDN/api/v1/settings/public")"
  check gw.login-page "200" "$(gw_code -L "https://$FQDN/login")"
  rc=$(gw_code "https://$FQDN/api/v1/user")
  case $rc in 401 | 403) rc=401or403 ;; esac
  check gw.unauthenticated-api "401or403" "$rc"
  log "waiting for /api/v1/status (it waits on a GitHub check that cannot succeed while egress is off)"
  wait "$SPID" || true
  SPID=
  dst_ver=$(jq -r '.version' "$WORK/status.json" 2>/dev/null || echo unreadable)
  check gw.status.version "$src_ver" "$dst_ver"

  echo "# authenticated reads on the copy, with the copy's own API key (read into a header file; never printed)"
  (umask 077; jq -r '"X-Api-Key: " + .main.apiKey' "$WORK/pod/settings.json" >"$WORK/hdr" 2>/dev/null) || true
  if [ -s "$WORK/hdr" ]; then
    check gw.auth.request-count "$(kv count.media_request "$WORK/expected.txt")" "$(gw_curl "https://$FQDN/api/v1/request/count" | jq -r '.total // "error"' 2>/dev/null || echo error)"
    check gw.auth.request-list-total "$(kv count.media_request "$WORK/expected.txt")" "$(gw_curl "https://$FQDN/api/v1/request?take=1" | jq -r '.pageInfo.results // "error"' 2>/dev/null || echo error)"
    check gw.auth.user-count "$(kv count.user "$WORK/expected.txt")" "$(gw_curl "https://$FQDN/api/v1/user?take=1" | jq -r '.pageInfo.results // "error"' 2>/dev/null || echo error)"
    for sec in radarr sonarr; do
      exp=$(jq -S -c "[.${sec}[] | $SVC_FIELDS] | sort_by(.hostname, .port, .is4k)" "$WORK/dump/settings.json" | h16)
      act=$(gw_curl "https://$FQDN/api/v1/settings/$sec" | jq -S -c "[.[] | $SVC_FIELDS] | sort_by(.hostname, .port, .is4k)" 2>/dev/null | h16)
      check "gw.auth.$sec-servers(host,port,flags)" "$exp" "$act"
    done
  else
    check gw.auth.api-key-read "an API key in settings.json" "none"
  fi
  if [ "$HOLD_AVAILABILITY" = 1 ]; then
    act=no
    if [ -s "$WORK/hdr" ] && gw_curl -f "https://$FQDN/api/v1/settings/jobs" 2>/dev/null |
      python3 -I -c '
import datetime, json, sys
parse = lambda stamp: datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00"))
date = sys.argv[1]
jobs = [job for job in json.load(sys.stdin) if job["id"] == "availability-sync"]
sys.exit(not (len(jobs) == 1 and jobs[0]["cronSchedule"] == date and jobs[0]["running"] is False
              and parse(jobs[0]["nextExecutionTime"]) == parse(date)))' "$AVAILABILITY_HOLD_DATE" 2>/dev/null; then
      act=yes
    fi
    check gw.auth.availability-sync-held yes "$act"
  fi
  rm -f "$WORK/hdr"
  if [ "${VERIFY_ROUTES:-0}" = 1 ]; then verify_routes "$pod"; fi

  local local_probe address_probe=error name_probe=error
  local_probe=$(probe_egress "$pod" 127.0.0.1 5055)
  check seerr.net.local-probe open "$local_probe"
  if [ "$local_probe" = open ]; then
    address_probe=$(probe_egress "$pod" 1.1.1.1 443)
    name_probe=$(probe_egress "$pod" example.com 443)
  fi
  check seerr.net.public-address-is-blocked closed "$address_probe"
  check seerr.net.public-name-is-blocked closed "$name_probe"

  reported=1
  if [ "$FAILS" -gt 0 ]; then echo "RESULT: $FAILS check(s) FAILED"; exit 1; fi
  echo "RESULT: all checks passed"
)

case ${1:-} in
  dump) source_dump cmd_dump "${2:-}" "exited:$SRC_CONTAINER" ;;
  restore) shift; cmd_restore "$@" ;;
  verify) shift; source_verify cmd_verify "$@" ;;
  *) usage ;;
esac
