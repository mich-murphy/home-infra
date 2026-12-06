#!/usr/bin/env bash
# Tautulli migration: copy config.ini and the SQLite database from docker-host
# (read-only), restore them into the cluster KUBECONFIG points at, and verify.
#
#   MIGRATE_SOURCE_HOST=user@host tautulli.sh dump <dir>
#   tautulli.sh restore <dir>
#   MIGRATE_SOURCE_HOST=user@host tautulli.sh verify <dir>
#   VERIFY_ROUTES=1 (verify) checks the saved Plex route.
#
# What is carried (and why): tautulli.db with its -wal and -shm, and config.ini.
# Not carried, recorded as counts in not-carried.txt: backups/ (the app's own
# scheduled zips of the same database, rewritten every backup_interval hours),
# cache/ (poster images and GitHub/Plex lookups, fetched again on demand),
# logs/ (the original's history, which stays on docker-host), exports/ and
# newsletters/ (empty), the two hand-made config.ini.bak-* files and the lock
# files (the app rewrites the lock files at start).
#
# Dump method: one `sudo tar` stream of the database, -wal, -shm and config.ini.
# The database is in WAL mode, so the three files must be read together
# (https://www.sqlite.org/wal.html). A copy taken while a writer is active may be
# inconsistent (https://www.sqlite.org/howtocorrupt.html), so dump records size,
# mtime and SHA-256 of all four files before and after the stream and retries
# until they are identical, then runs PRAGMA integrity_check on a laptop copy.
# Nothing is written on docker-host and nothing is stopped.
# SOURCE_STOPPED=1: stop tautulli, without removing it, for dump and verify; Plex is not required.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
# shellcheck source-path=SCRIPTDIR
. "$HERE/lib.sh"

NS=tautulli
KS=tautulli
DEPLOY=tautulli
PVC=config
HELPER=tautulli-restore
FQDN=tautulli.local.elmurphy.com
SRC_DATA=/var/lib/docker/volumes/tautulli-data/_data
SRC_CONTAINER=tautulli
DB_FILES="tautulli.db tautulli.db-wal tautulli.db-shm"
SRC_FILES="$DB_FILES config.ini"

usage() { die "usage: $0 dump <dir> | restore <dir> | verify <dir>"; }
h16() { shasum -a 256 | cut -c1-16; }

# shellcheck disable=SC2016  # expanded by the remote shell
# Size, mtime and SHA-256 of the four files. Reads only.
src_state() {
  if [ "$SOURCE_STOPPED" = 1 ]; then
    # shellcheck disable=SC2086  # SRC_FILES is a word list
    source_sqlite_files state "$SRC_DATA" $SRC_FILES
    return
  fi
  # shellcheck disable=SC2086  # SRC_FILES is a word list
  src_run sudo -n sh -c 'cd "$1" && shift && for f in "$@"; do printf "%s %s %s %s\n" "$f" "$(stat -c %s "$f")" "$(stat -c %Y "$f")" "$(sha256sum < "$f" | cut -c1-64)"; done' _ "$SRC_DATA" $SRC_FILES
}

# src_tar: the four files as one tar stream on stdout (read-only sudo tar).
src_tar() {
  if [ "$SOURCE_STOPPED" = 1 ]; then
    # shellcheck disable=SC2086  # SRC_FILES is a word list
    source_sqlite_files tar "$SRC_DATA" $SRC_FILES
    return
  fi
  # shellcheck disable=SC2086
  src_run sudo -n tar -C "$SRC_DATA" -cf - $SRC_FILES
}

# fetch_consistent <tar>: stream the files until the state before and after is
# identical. Sets ATTEMPTS and STATE.
fetch_consistent() {
  local out=$1 before after
  ATTEMPTS=0
  for _ in 1 2 3 4 5 6 7 8; do
    ATTEMPTS=$((ATTEMPTS + 1))
    log "attempt $ATTEMPTS: recording size, mtime and SHA-256 of the database, -wal, -shm and config.ini"
    # Called in a conditional, so errexit does not protect these reads.
    if before=$(src_state) && [ -n "$before" ]; then
      log "streaming with sudo tar (read-only)"
      if src_tar >"$out.part" && [ -s "$out.part" ] &&
        after=$(src_state) && [ -n "$after" ]; then
        if [ "$before" = "$after" ]; then
          if ! chmod 600 "$out.part" || ! mv "$out.part" "$out"; then break; fi
          STATE=$before
          return 0
        fi
        log "a source file changed during the copy"
      else
        log "could not read the source archive or its final state"
      fi
    else
      log "could not read an initial source state"
    fi
    [ "$SOURCE_STOPPED" = 0 ] || break
  done
  rm -f "$out.part"
  return 1
}

tables() { sqlite3 "$1" "select name from sqlite_master where type='table' and name not like 'sqlite_%' order by 1"; }

# analyze <tar> <out>: extract a throwaway copy on this machine, run
# integrity_check, and write integrity=, count.<table>= and sha.<table>= (a hash
# of the sorted rendered rows) for every table. Runs in a subshell so that its
# own exit trap removes the throwaway copy (personal data) on failure too.
analyze() (
  local tar=$1 out=$2 t d integ
  d=$(mktemp -d)
  trap 'rm -rf "$d"' EXIT
  chmod 700 "$d"
  tar -C "$d" -xf "$tar"
  integ=$(sqlite3 "$d/tautulli.db" 'PRAGMA integrity_check;' | tr '\n' ' ' | sed 's/ $//')
  {
    echo "integrity=$integ"
    for t in $(tables "$d/tautulli.db"); do
      echo "count.$t=$(sqlite3 "$d/tautulli.db" "select count(*) from \"$t\"")"
      echo "sha.$t=$(sqlite3 "$d/tautulli.db" "select * from \"$t\"" | LC_ALL=C sort | h16)"
    done
  } >"$out"
)

cmd_dump() {
  local dir=${1:-}
  [ -n "$dir" ] || usage
  need ssh sqlite3 shasum tar
  mkdir -p "$dir"
  chmod 700 "$dir"
  fetch_consistent "$dir/data.tar" || die "no consistent copy after $ATTEMPTS attempts; run dump again"
  analyze "$dir/data.tar" "$dir/summary.txt"
  printf '%s\n' "$STATE" | awk '{ print $1 " size=" $2 " mtime=" $3 " sha256=" $4 }' >"$dir/source-files.txt"
  date -u +%Y-%m-%dT%H:%M:%SZ >"$dir/dumped-at.txt"
  echo "$ATTEMPTS" >"$dir/attempts.txt"
  shasum -a 256 "$dir/data.tar" | cut -c1-64 >"$dir/data.tar.sha256"
  # What stays behind on docker-host, as counts.
  # shellcheck disable=SC2016  # expanded by the remote shell
  src_run sudo -n sh -c 'cd "$1" && for d in backups cache logs exports newsletters; do printf "%s files=%s kib=%s\n" "$d" "$(find "$d" -type f | wc -l)" "$(du -sk "$d" | cut -f1)"; done; printf "config.ini.bak files=%s\n" "$(ls | grep -c "^config.ini.bak")"; printf "scheduled db backups=%s\n" "$(ls backups | grep -c "sched.db.zip$")"' _ "$SRC_DATA" >"$dir/not-carried.txt"
  chmod 600 "$dir"/*
  if [ "$SOURCE_STOPPED" = 1 ]; then
    log "cold files matched before and after the stream ($ATTEMPTS attempt(s))"
  else
    log "dump consistent after $ATTEMPTS attempt(s): the four files were identical before and after the stream. Recorded:"
    cat "$dir/source-files.txt" "$dir/not-carried.txt" "$dir/summary.txt"
  fi
  grep -qx 'integrity=ok' "$dir/summary.txt" || die "integrity_check on the copy did not say ok"
}

# PREP: the extracted copy restore works on; removed by every exit path.
PREP=
restore_state() {
  rm -rf "$PREP"
  log "removing the helper pod, resuming Flux and scaling Tautulli to $RESTORE_REPLICAS"
  kubectl delete pod "$HELPER" -n "$NS" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  flux_resume "$KS"
  kubectl scale "deploy/$DEPLOY" -n "$NS" --replicas="$RESTORE_REPLICAS" >/dev/null
  kubectl rollout status "deploy/$DEPLOY" -n "$NS" --timeout=300s >&2
}

cmd_restore() {
  local dir=${1:-} image prep want_db want_ini got
  [ -f "$dir/data.tar" ] || die "no $dir/data.tar"
  need kubectl sqlite3 tar shasum
  # Parallel-run guard: the copy holds the original's Plex token.
  refuse_cutover_egress "$NS" restore
  prep=$(mktemp -d)
  PREP=$prep
  trap 'rm -rf "$PREP"' EXIT
  chmod 700 "$prep"
  # Ship one self-contained database file: fold the -wal into it on this machine
  # (on the extracted copy only), so no -wal or stale -shm is carried.
  tar -C "$prep" -xf "$dir/data.tar"
  sqlite3 "$prep/tautulli.db" 'PRAGMA wal_checkpoint(TRUNCATE);' >/dev/null
  [ "$(sqlite3 "$prep/tautulli.db" 'PRAGMA integrity_check;')" = ok ] || die "integrity_check failed after the checkpoint"
  rm -f "$prep/tautulli.db-shm" "$prep/tautulli.db-wal"
  want_db=$(shasum -a 256 "$prep/tautulli.db" | cut -c1-64)
  want_ini=$(shasum -a 256 "$prep/config.ini" | cut -c1-64)
  COPYFILE_DISABLE=1 tar -C "$prep" -cf "$prep/prepared.tar" tautulli.db config.ini
  RESTORE_REPLICAS=$(kubectl get "deploy/$DEPLOY" -n "$NS" -o jsonpath='{.spec.replicas}')
  RESTORE_REPLICAS=${RESTORE_REPLICAS:-1}
  [ "$RESTORE_REPLICAS" -gt 0 ] || RESTORE_REPLICAS=1
  image=$(kubectl get "deploy/$DEPLOY" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')
  trap restore_state EXIT
  log "suspending Flux Kustomization $KS and stopping Tautulli"
  flux_suspend "$KS"
  kubectl scale "deploy/$DEPLOY" -n "$NS" --replicas=0 >/dev/null
  kubectl wait --for=delete pod -l app.kubernetes.io/name=tautulli -n "$NS" --timeout=120s >/dev/null
  kubectl delete pod "$HELPER" -n "$NS" --ignore-not-found --wait=true >/dev/null
  log "starting a helper pod on the config volume (same image, user 1000:1000)"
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
          mountPath: /config
  volumes:
    - name: config
      persistentVolumeClaim:
        claimName: $PVC
EOF
  kubectl wait --for=condition=Ready "pod/$HELPER" -n "$NS" --timeout=180s >/dev/null
  log "emptying the config volume, then unpacking the copy (replaces any earlier restore)"
  kubectl exec -n "$NS" "$HELPER" -- find /config -mindepth 1 -delete
  kubectl exec -i -n "$NS" "$HELPER" -- tar -C /config --no-same-owner -xf - <"$prep/prepared.tar"
  rm -rf "$prep"
  got=$(kubectl exec -n "$NS" "$HELPER" -- sha256sum /config/tautulli.db | cut -c1-64)
  check restore.tautulli.db-sha256 "$want_db" "$got"
  got=$(kubectl exec -n "$NS" "$HELPER" -- sha256sum /config/config.ini | cut -c1-64)
  check restore.config.ini-sha256 "$want_ini" "$got"
  [ "$FAILS" -eq 0 ] || die "a file on the volume differs from the one sent"
  # shellcheck disable=SC2016  # expanded inside the container
  kubectl exec -n "$NS" "$HELPER" -- sh -c 'ls -ln /config | tail -n +2 | awk "{print \$1, \$3\":\"\$4, \$5, \$9}"'
  log "restore finished; Tautulli starts when the trap scales it back up"
}

# Tables whose rows only change when Plex data arrives or an administrator edits
# something. On the isolated copy (no Plex) they must stay byte-identical, so
# each is compared by count and by a hash of its sorted rows. The rest are
# caches, logs and live-session tables the app writes by itself: count only,
# reported as INFO.
# config.ini keys the app rewrites by itself at start while plex.tv is unreachable.
REWRITTEN="[PMS].pms_plexpass"
HASHED="library_sections mobile_devices newsletters notifiers recently_added session_history session_history_media_info session_history_metadata sessions_continued user_login users version_info"

pod_name() {
  kubectl get pod -n "$NS" -l app.kubernetes.io/name=tautulli -o json |
    jq -r '[.items[] | select(.metadata.deletionTimestamp == null and .status.phase == "Running")][0].metadata.name // empty'
}

verify_cleanup() { rm -rf "$WORK"; }

# wait_status: after a restart the Gateway answers 503 until the pod is ready.
wait_status() {
  local n out code
  for n in $(seq 1 36); do
    out=$(gw_curl -w '\n%{http_code}' "https://$FQDN/status" 2>/dev/null || true)
    code=${out##*$'\n'}
    if [ "$code" = 200 ]; then
      printf '%s\n' "${out%$'\n'*}"
      return 0
    fi
    log "attempt $n: /status through the Gateway answered HTTP ${code:-none}; waiting"
    sleep 5
  done
  die "the copy never answered /status through the Gateway"
}

# api <cmd[&param=value]>: authenticated read; the key travels in $WORK/hdr only.
api() { gw_curl "https://$FQDN/api/v2?cmd=$1" 2>/dev/null || true; }

verify_routes() {
  local status
  # Use PmsConnect.get_libraries_list's GET with the saved token, without
  # importing Tautulli or invoking a refresh that updates the local database.
  status=$(kubectl exec -n "$NS" "$1" -- python3 -I -c '
from configparser import ConfigParser
from http.client import HTTPConnection

try:
    config = ConfigParser(interpolation=None)
    config.read("/config/config.ini")
    pms = config["PMS"]
    url = pms.get("pms_url", "").rstrip("/")
    if (pms["pms_ip"] != "plex" or pms.getint("pms_port") != 32400 or pms.getboolean("pms_ssl")
            or url not in ("", "http://plex:32400")):
        print("unexpected-target")
    elif not pms["pms_token"]:
        print("missing-key")
    else:
        conn = HTTPConnection(pms["pms_ip"], pms.getint("pms_port"), timeout=5)
        conn.request("GET", "/library/sections", headers={"X-Plex-Token": pms["pms_token"]})
        print(conn.getresponse().status)
        conn.close()
except OSError:
    print("000")
except Exception:
    print("probe-error")' 2>/dev/null) || status=probe-error
  check tautulli.routes.plex 200 "$status"
}

# flat <config.ini>: one sorted "section.key=value" line per setting.
flat() {
  awk '/^\[/ { s = $0; next } /^[A-Za-z0-9_]+ = / { k = $1; sub(/^[^=]*= ?/, ""); print s "." k "=" $0 }' "$1" | LC_ALL=C sort
}

# agent_types <table>: count and agent type names only, from the dump copy in $WORK.
agent_types() {
  printf 'INFO %-34s count=%s types: %s\n' "$1" "$(sqlite3 -readonly "$WORK/tautulli.db" "select count(*) from $1")" \
    "$(sqlite3 -readonly "$WORK/tautulli.db" "select agent_name || ' x' || count(*) from $1 group by agent_name" | tr '\n' ',' | sed 's/,$//')"
}

# A DNS or TLS timeout (or a broken exec) is not a blocked TCP connection.
probe_egress() {
  # shellcheck disable=SC2016 # the script expands in the pod
  timeout 20 kubectl exec -n "$NS" "deploy/$DEPLOY" -- sh -c 'rc=0
    out=$(LC_ALL=C curl -q -sS --noproxy "*" --connect-timeout 3 --max-time 5 \
      -o /dev/null -w "%{time_connect}" "$1" 2>&1) || rc=$?
    case "$rc:$out" in
      0:*) echo open ;;
      28:*"Connection timed out"*0.000000|28:*"Failed to connect"*0.000000) echo closed ;;
      *) echo error ;;
    esac' _ "$1" </dev/null 2>/dev/null || echo error
}

cmd_verify() {
  VERIFY_REPORTED=0
  trap 'if [ "$VERIFY_REPORTED" = 0 ]; then echo "RESULT: verify aborted"; fi' EXIT
  source_validate_mode
  local dir=${1:-} pod k exp act src_img dst_img src_ver tries changed unexpected rewritten gws gwd n hits
  [ -f "$dir/summary.txt" ] || die "no $dir/summary.txt (run dump first)"
  need kubectl ssh jq shasum curl sqlite3 awk tar
  if [ "$SOURCE_STOPPED" = 1 ]; then source_check_exited "$SRC_CONTAINER"; fi
  gw_setup "$FQDN"
  trap 'if [ "$VERIFY_REPORTED" = 0 ]; then echo "RESULT: verify aborted"; fi; verify_cleanup' EXIT
  log "waiting for the rollout"
  kubectl rollout status "deploy/$DEPLOY" -n "$NS" --timeout=300s >&2
  pod=$(pod_name)
  [ -n "$pod" ] || die "no running Tautulli pod"
  gwd=$(wait_status)

  echo "# the dump files, tied to the dump-time record ($(cat "$dir/dumped-at.txt"), $(cat "$dir/attempts.txt") attempt(s))"
  check dump.data.tar-sha256 "$(cat "$dir/data.tar.sha256")" "$(shasum -a 256 "$dir/data.tar" | cut -c1-64)"
  # Expected hashes are recomputed here from the dumped files with this machine's
  # sqlite3, the same build that reads the copy, so REAL rendering cannot differ.
  analyze "$dir/data.tar" "$WORK/dump-summary.txt"
  check dump.integrity "$(grep '^integrity=' "$dir/summary.txt")" "$(grep '^integrity=' "$WORK/dump-summary.txt")"
  check dump.row-counts-vs-record "$(grep '^count\.' "$dir/summary.txt" | h16)" "$(grep '^count\.' "$WORK/dump-summary.txt" | h16)"

  echo "# the copy's API key goes to a mode-600 header file in a mode-700 temp dir, removed on exit"
  (umask 077; printf 'X-Api-Key: %s\n' "$(kubectl exec -n "$NS" "$pod" -- sed -n 's/^api_key = //p' /config/config.ini)" >"$WORK/hdr")
  (umask 077; sed 's/^X-Api-Key: //' "$WORK/hdr" >"$WORK/keypat")
  check api-key.length 32 "$(($(wc -c <"$WORK/keypat") - 1))"

  echo "# version"
  src_img=$(src_run docker inspect "$SRC_CONTAINER" --format '{{.Config.Image}}')
  dst_img=$(kubectl get pod "$pod" -n "$NS" -o jsonpath='{.spec.containers[0].image}')
  check version.image "$src_img" "$dst_img"
  src_ver=$(src_run sudo -n cat "$SRC_DATA/version.lock")
  check version.source-version.lock "$(printf %s "$src_img" | sed 's/.*:\(v[0-9.]*\)-ls.*/\1/')" "$src_ver"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    src_ver=$(source_image_tag "$src_img")
    src_ver=${src_ver%%-ls*}
  fi
  check version.copy-api "$src_ver" "$(api get_tautulli_info | jq -r '.response.data.tautulli_version // "error"')"
  if [ "$SOURCE_STOPPED" = 0 ]; then
    gws=$(src_run docker exec "$SRC_CONTAINER" curl -fsS http://127.0.0.1:8181/status)
    check status.body-original-vs-copy "$gws" "$gwd"
  fi

  echo "# config.ini: copy against the dump (names only, values are never printed)"
  tar -xOf "$dir/data.tar" config.ini >"$WORK/dump.ini"
  kubectl exec -n "$NS" "$pod" -- cat /config/config.ini >"$WORK/copy.ini"
  check config.ini.setting-count "$(flat "$WORK/dump.ini" | wc -l | tr -d ' ')" "$(flat "$WORK/copy.ini" | wc -l | tr -d ' ')"
  changed=$(comm -3 <(flat "$WORK/dump.ini") <(flat "$WORK/copy.ini") | sed 's/^[[:space:]]*//; s/=.*//' | sort -u | tr '\n' ' ' | sed 's/ $//')
  unexpected=
  rewritten=
  for k in $changed; do
    case " $REWRITTEN " in *" $k "*) rewritten="$rewritten $k" ;; *) unexpected="$unexpected $k" ;; esac
  done
  check config.ini.unexpected-changed-keys "" "${unexpected# }"
  if [ -z "$changed" ]; then
    check config.ini-sha256 "$(shasum -a 256 "$WORK/dump.ini" | cut -c1-64)" "$(shasum -a 256 "$WORK/copy.ini" | cut -c1-64)"
  elif [ -n "$rewritten" ]; then
    printf 'INFO %-34s rewritten by the app itself:%s (plex.tv is unreachable, so get_plexpass_status() is False and plextv.py:82-83 rewrites pms_plexpass)\n' config.ini.rewritten-keys "$rewritten"
  fi

  echo "# database: copy read from the running pod against the dump recomputed above"
  tries=0
  while :; do
    tries=$((tries + 1))
    # shellcheck disable=SC2086  # DB_FILES is a word list
    kubectl exec -n "$NS" "$pod" -- tar -C /config -cf - $DB_FILES >"$WORK/copy.tar"
    analyze "$WORK/copy.tar" "$WORK/copy-summary.txt"
    grep -qx 'integrity=ok' "$WORK/copy-summary.txt" && break
    [ "$tries" -lt 3 ] || break
  done
  check db.integrity_check ok "$(sed -n 's/^integrity=//p' "$WORK/copy-summary.txt")"
  check db.table-list "$(sed -n 's/^count\.\([^=]*\)=.*/\1/p' "$WORK/dump-summary.txt" | tr '\n' ' ')" "$(sed -n 's/^count\.\([^=]*\)=.*/\1/p' "$WORK/copy-summary.txt" | tr '\n' ' ')"
  while read -r k; do
    exp=$(sed -n "s/^count\\.$k=//p" "$WORK/dump-summary.txt")
    act=$(sed -n "s/^count\\.$k=//p" "$WORK/copy-summary.txt")
    case " $HASHED " in
      *" $k "*)
        check "db.count.$k" "$exp" "$act"
        check "db.sha.$k(content)" "$(sed -n "s/^sha\\.$k=//p" "$WORK/dump-summary.txt")" "$(sed -n "s/^sha\\.$k=//p" "$WORK/copy-summary.txt")"
        ;;
      *)
        if [ "$exp" = "$act" ]; then
          printf 'INFO %-34s dump=%s copy=%s (cache/log/live table, count only; unchanged)\n' "db.count.$k" "$exp" "$act"
        else
          printf 'INFO %-34s dump=%s copy=%s (cache/log/live table the app writes by itself; changed)\n' "db.count.$k" "$exp" "$act"
        fi
        ;;
    esac
  done < <(sed -n 's/^count\.\([^=]*\)=.*/\1/p' "$WORK/dump-summary.txt")
  echo "# notifiers and newsletters configured in the dump (agent type names and counts only)"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    tar -C "$WORK" --exclude=config.ini -xf "$dir/data.tar"
    # Apple's sqlite3 needs a WAL file for a read-only open in WAL mode.
    [ -f "$WORK/tautulli.db-wal" ] || : >"$WORK/tautulli.db-wal"
  else
    tar -C "$WORK" -xf "$dir/data.tar" tautulli.db tautulli.db-wal tautulli.db-shm
  fi
  agent_types notifiers
  agent_types newsletters
  rm -f "$WORK"/tautulli.db*

  echo "# through the Gateway (verified TLS, mode=$MODE)"
  mv "$WORK/hdr" "$WORK/hdr.off"
  check gw.status "200" "$(gw_curl -o /dev/null -w '%{http_code}' "https://$FQDN/status")"
  check gw.login-page "200" "$(gw_curl -o /dev/null -w '%{http_code}' "https://$FQDN/auth/login")"
  check gw.unauthenticated-api "401" "$(gw_curl -o /dev/null -w '%{http_code}' "https://$FQDN/api/v2?cmd=get_users")"
  mv "$WORK/hdr.off" "$WORK/hdr"
  echo "# authenticated API reads on the copy, against the database"
  check gw.api.history-recordsTotal "$(sed -n 's/^count\.session_history=//p' "$WORK/dump-summary.txt")" "$(api 'get_history&length=1' | jq -r '.response.data.recordsTotal // "error"')"
  check gw.api.user-count "$(sed -n 's/^count\.users=//p' "$WORK/dump-summary.txt")" "$(api get_users | jq -r '.response.data | length // "error"')"
  check gw.api.users-table-recordsTotal "$(sed -n 's/^count\.users=//p' "$WORK/dump-summary.txt")" "$(api 'get_users_table&length=1' | jq -r '.response.data.recordsTotal // "error"')"
  check gw.api.library-count "$(sed -n 's/^count\.library_sections=//p' "$WORK/dump-summary.txt")" "$(api get_library_names | jq -r '.response.data | length // "error"')"
  check gw.api.notifier-count "$(sed -n 's/^count\.notifiers=//p' "$WORK/dump-summary.txt")" "$(api get_notifiers | jq -r '.response.data | length // "error"')"
  check gw.api.newsletter-count "$(sed -n 's/^count\.newsletters=//p' "$WORK/dump-summary.txt")" "$(api get_newsletters | jq -r '.response.data | length // "error"')"
  rm -f "$WORK/hdr"

  echo "# the API key must not appear in the app's logs (read with the key as a grep pattern file)"
  hits=$(kubectl logs -n "$NS" "$pod" | grep -c -F -f "$WORK/keypat" || true)
  check log.api-key-in-stdout-log 0 "$hits"
  # shellcheck disable=SC2016  # expanded inside the pod
  hits=$(kubectl exec -n "$NS" "$pod" -- sh -c 'sed -n "s/^api_key = //p" /config/config.ini | grep -r -c -F -f - /config/logs || true' | awk -F: '{ n += $NF } END { print n + 0 }')
  check log.api-key-in-log-files 0 "$hits"
  rm -f "$WORK/keypat"

  if [ "$SOURCE_STOPPED" = 0 ]; then
    echo "# the original's live values, for context (fresh consistent read-only copy; people keep watching)"
  fi
  if [ "$SOURCE_STOPPED" = 0 ] && fetch_consistent "$WORK/live.tar"; then
    analyze "$WORK/live.tar" "$WORK/live-summary.txt"
    while read -r k; do
      exp=$(sed -n "s/^count\\.$k=//p" "$WORK/dump-summary.txt")
      act=$(sed -n "s/^count\\.$k=//p" "$WORK/live-summary.txt")
      [ "$exp" = "$act" ] || printf 'INFO live source count.%-28s dump=%s now=%s\n' "$k" "$exp" "$act"
    done < <(sed -n 's/^count\.\([^=]*\)=.*/\1/p' "$WORK/live-summary.txt")
    printf 'INFO live source fetched in %s attempt(s); tables with unchanged counts are not listed\n' "$ATTEMPTS"
  elif [ "$SOURCE_STOPPED" = 0 ]; then
    echo "INFO live source: no consistent copy after $ATTEMPTS attempts (the original was writing); skipped"
  fi
  if [ "${VERIFY_ROUTES:-0}" = 1 ]; then verify_routes "$pod"; fi
  # Prove the in-pod probe works locally before interpreting a blocked connection.
  local local_probe address_probe=not-probed name_probe=not-probed
  local_probe=$(probe_egress http://127.0.0.1:8181/status)
  check tautulli.net.local-probe open "$local_probe"
  if [ "$local_probe" = open ]; then
    address_probe=$(probe_egress https://1.1.1.1/)
    name_probe=$(probe_egress https://example.com/)
  fi
  check tautulli.net.public-address-is-blocked closed "$address_probe"
  check tautulli.net.public-name-is-blocked closed "$name_probe"

  n=$FAILS
  VERIFY_REPORTED=1

  if [ "$n" -gt 0 ]; then echo "RESULT: $n check(s) FAILED"; exit 1; fi
  echo "RESULT: all checks passed"
}

case ${1:-} in
  dump) source_dump cmd_dump "${2:-}" "exited:$SRC_CONTAINER" ;;
  restore) shift; cmd_restore "$@" ;;
  verify) shift; cmd_verify "$@" ;;
  *) usage ;;
esac
