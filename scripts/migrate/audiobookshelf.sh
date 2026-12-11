#!/usr/bin/env bash
# Audiobookshelf migration: copy the state from docker-host (read-only), restore
# it into the cluster KUBECONFIG points at, and verify the copy.
#
#   MIGRATE_SOURCE_HOST=user@host audiobookshelf.sh dump <dir>
#   audiobookshelf.sh restore <dir>
#   MIGRATE_SOURCE_HOST=user@host audiobookshelf.sh sample <dir>   # DEV ONLY
#   MIGRATE_SOURCE_HOST=user@host audiobookshelf.sh verify <dir>
#
# Which database is live: the node process holds /config/absdatabase.sqlite
# open (CONFIG_PATH=/config). The file of the same size under /metadata is a
# stale June copy that nothing opens; it is not copied. The app keeps covers and
# author images under /metadata (METADATA_PATH); /config/{items,authors,cache}
# are not referenced by any database row and are not copied.
#
# Method: the live database is streamed with `sudo cat` (nothing is written on the
# source, no sqlite3 runs there). The app uses SQLite's default rollback journal
# (journal_mode=delete, seen in the copy), so a consistent file has no -journal
# beside it. dump therefore retries until size and mtime are identical before and
# after the read and no -journal/-wal/-shm file exists, then runs
# PRAGMA integrity_check on the laptop copy.
#
# Env: SAMPLE_MAX_MIB (default 300) size budget of `sample`.
# SOURCE_STOPPED=1: stop audiobookshelf, do not remove it; use for dump and verify.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
# shellcheck source-path=SCRIPTDIR
. "$HERE/lib.sh"

NS=audiobookshelf
KS=audiobookshelf
DEP=audiobookshelf
HELPER=audiobookshelf-restore
SAMPLE_NS=audiobookshelf-sample
FQDN=audiobookshelf.local.elmurphy.com
SRC_DATA=/var/lib/docker/volumes/audiobookshelf-data/_data
SRC_META=/var/lib/docker/volumes/audiobookshelf-metadata/_data
SRC_LIB=/mnt/audiobooks
DB=absdatabase.sqlite
SAMPLE_MAX_MIB=${SAMPLE_MAX_MIB:-300}
# Dev only: where the cluster config's hostPath volume lives on the node.
DEV_LIB_HOSTPATH=/var/lib/dev-volumes/audiobooks

usage() { die "usage: $0 dump <dir> | restore <dir> | sample <dir> | verify <dir>"; }

h16() { shasum -a 256 | cut -c1-16; }
sq() { sqlite3 -readonly "$1" "$2"; }
tables() { sq "$1" "select name from sqlite_master where type='table' and name not like 'sqlite_%' order by 1"; }
# rows <db> <table>: every row, one JSON object per line, ordered by the first column.
rows() { sqlite3 -readonly -json "$1" "select * from \"$2\" order by 1"; }

# summarize <db>: key=value lines: counts and content hashes per table, OIDC facts.
# Row contents (users, tokens) are only ever hashed, never printed.
summarize() {
  local db=$1 t host
  echo "sqlite.sha256=$(h16 <"$db")"
  echo "integrity=$(sq "$db" 'pragma integrity_check')"
  for t in $(tables "$db"); do
    echo "count.$t=$(sq "$db" "select count(*) from \"$t\"")"
    echo "sha.$t=$(rows "$db" "$t" | h16)"
  done
  echo "auth.methods=$(sq "$db" "select json_extract(value,'\$.authActiveAuthMethods') from settings where key='server-settings'")"
  host=$(sq "$db" "select coalesce(json_extract(value,'\$.authOpenIDIssuerURL'),'') from settings where key='server-settings'" | sed -E 's|^[a-z]+://([^/]+).*|\1|')
  echo "oidc.issuer-host=${host:-none}"
}

# src_dbstate: size, mtime and the number of journal/wal/shm files beside the live database.
src_dbstate() {
  # shellcheck disable=SC2016  # expanded by the remote shell
  SOURCE_STOPPED=1 src_framed sudo -n sh -c 'state=$(stat -c "%s %Y" "$1") || exit 1
    count=0; for f in "$1-journal" "$1-wal" "$1-shm"; do
      if [ -e "$f" ]; then count=$((count+1)); fi
    done
    printf "%s %s\n%s\n" "$state" "$count" .complete' _ "$SRC_DATA/$DB"
}

# fetch_live_db <out>: consistent copy of the live database, or return failure.
fetch_live_db() {
  local out=$1 a b n sz ic
  for n in 1 2 3 4 5 6; do
    if a=$(src_dbstate) && [[ $a =~ ^[1-9][0-9]*\ -?[0-9]+\ 0$ ]] &&
      src_run sudo -n cat "$SRC_DATA/$DB" >"$out.part" 2>/dev/null &&
      b=$(src_dbstate) && [ "$a" = "$b" ] &&
      sz=$(wc -c <"$out.part" | tr -d ' ') && [ "${a%% *}" = "$sz" ] &&
      ic=$(sq "$out.part" 'pragma integrity_check' 2>/dev/null) && [ "$ic" = ok ] &&
      chmod 600 "$out.part" && mv "$out.part" "$out"; then
      log "database copy is consistent (size and mtime unchanged, no journal file, integrity_check=ok)"
      return 0
    fi
    [ "$SOURCE_STOPPED" = 0 ] || break
    log "attempt $n: database read failed, changed, or did not pass integrity_check"
    sleep 2
  done
  rm -f "$out.part"
  return 1
}

# Trailing marker distinguishes an empty tree from a missing or short source response.
source_tree_hashes() {
  # shellcheck disable=SC2016  # expanded by the remote shell
  {
    SOURCE_STOPPED=1 src_framed sudo -n sh -c 'cd "$1" && shift && find "$@" -type f -exec sha256sum {} + && printf "%s\n" .complete' _ "$@" || return 1
    # Keep the marker in the sorted manifest for compatibility with the recorded hash.
    printf '%s\n' .complete
  } | LC_ALL=C sort
}

archive_tree_hashes() {
  python3 -I -c '
import hashlib, sys, tarfile
with tarfile.open(sys.argv[1], "r|") as tar:
    roots = set(sys.argv[2:])
    for member in tar:
        if member.isdir():
            roots.discard(member.name)
        elif member.isreg():
            h = hashlib.sha256()
            with tar.extractfile(member) as f:
                for block in iter(lambda: f.read(1 << 20), b""):
                    h.update(block)
            print(h.hexdigest(), "", member.name)
    if roots:
        sys.exit(1)
print(".complete")
' "$@" 2>/dev/null | LC_ALL=C sort
}

fetch_tree() {
  local out=$1 root=$2 n before after actual
  shift 2
  for n in 1 2 3; do
    if before=$(source_tree_hashes "$root" "$@") &&
      src_run sudo -n tar -C "$root" -cf - "$@" >"$out.part" 2>/dev/null && tar_complete "$out.part" 2>/dev/null &&
      after=$(source_tree_hashes "$root" "$@") && [ "$before" = "$after" ] &&
      actual=$(archive_tree_hashes "$out.part" "$@") && [ "$before" = "$actual" ]; then
      chmod 600 "$out.part"
      mv "$out.part" "$out"
      TREE_FILES=$(awk '$0 != ".complete" { n++ } END { print n+0 }' <<<"$actual")
      TREE_HASH=$(printf '%s\n' "$actual" | h16)
      return 0
    fi
    [ "$SOURCE_STOPPED" = 0 ] || break
    log "archive read failed or a file changed (attempt $n); retrying"
  done
  die 'could not read a consistent source archive'
}

cmd_dump() (
  local dir=${1:-} image status config_files
  [ -n "$dir" ] || usage
  need ssh sqlite3 jq shasum tar python3
  mkdir -p "$dir"
  chmod 700 "$dir"
  trap 'rm -f "$dir"/*.part' EXIT
  rm -f -- "$dir/dumped-at.txt"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    # shellcheck disable=SC2016
    image=$(src_framed sh -c 'docker inspect "$1" --format "$2" && printf "%s\n" .complete' _ audiobookshelf '{{.Config.Image}}') || die 'cannot inspect Audiobookshelf image'
    status=$(source_image_tag "$image")
    echo "server.version=${status#v}" >"$dir/summary.txt"
  else
    # shellcheck disable=SC2016
    status=$(src_framed sh -c 'docker exec "$1" wget -qO- "$2" && printf "\n%s\n" .complete' _ audiobookshelf http://127.0.0.1/status) || die 'cannot read Audiobookshelf status'
    status=$(jq -er '.serverVersion | strings | select(length > 0)' <<<"$status") || die 'missing server version'
    echo "server.version=$status" >"$dir/summary.txt"
  fi
  fetch_live_db "$dir/$DB" || die 'could not get a consistent copy of the live database'
  summarize "$dir/$DB" >>"$dir/summary.txt"

  log "copying /config/migrations and /metadata/{items,authors,backups} (excluded: /metadata/cache, a regenerable image cache; logs, streams and tmp, which are not state)"
  fetch_tree "$dir/config.tar" "$SRC_DATA" migrations
  config_files=$TREE_FILES
  fetch_tree "$dir/metadata.tar" "$SRC_META" items authors backups
  {
    echo "metadata.files-before-after=$TREE_HASH"
    echo "metadata.tar.sha256=$(h16 <"$dir/metadata.tar")"
    echo "metadata.files=$TREE_FILES"
    echo "config.files=$config_files"
  } >>"$dir/summary.txt"
  date -u +%Y-%m-%dT%H:%M:%SZ >"$dir/dumped-at.txt"
  log "dump consistent. Recorded state:"
  cat "$dir/summary.txt"
)

# put_tar <tar-file> <dest-dir> <path>...: unpack a tar into the helper pod through
# `kubectl exec -i ... tar -xf -`, then compare one hash over the content hash and
# path of every file under the listed top-level <path>s on the volume with the same
# hash of the tar's own content, so a short stream cannot pass silently (a list of
# names alone would accept a last file that was cut off). The tar is unpacked beside
# itself in the dump directory to compute the expected value. Retried up to 4 times.
# Why tar: a plain `cat >file` over `kubectl exec -i` truncates in busybox-based
# images (observed here: a 12 MB file arrived as exactly 32768 bytes); tar streams
# arrived complete.
put_tar() {
  local src=$1 dest=$2 n want got tmp
  shift 2
  tmp=$(mktemp -d "$(dirname "$src")/.unpack.XXXXXX")
  tar -C "$tmp" -xf "$src"
  want=$(cd "$tmp" && find "$@" -type f -exec shasum -a 256 {} + | LC_ALL=C sort | h16)
  rm -rf "$tmp"
  for n in 1 2 3 4; do
    kubectl exec -i -n "$NS" "$HELPER" -- tar -C "$dest" --no-same-owner -xf - <"$src" 2>/dev/null || true
    # shellcheck disable=SC2016  # expanded by the container's shell
    got=$(kubectl exec -n "$NS" "$HELPER" -- sh -c 'cd "$1" && shift && find "$@" -type f -exec sha256sum {} + | LC_ALL=C sort | sha256sum | cut -c1-16' _ "$dest" "$@")
    [ "$got" = "$want" ] && return 0
    log "unpacking $(basename "$src") into $dest failed (attempt $n); retrying"
  done
  die "could not unpack $(basename "$src") into the helper pod"
}

RESTORE_REPLICAS=1
restore_state() {
  log "removing the helper pod, resuming Flux and scaling audiobookshelf to $RESTORE_REPLICAS"
  kubectl delete pod "$HELPER" -n "$NS" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  flux_resume "$KS"
  kubectl scale "deploy/$DEP" -n "$NS" --replicas="$RESTORE_REPLICAS" >/dev/null
  kubectl rollout status "deploy/$DEP" -n "$NS" --timeout=300s >&2
}

cmd_restore() {
  local dir=${1:-} image want got
  [ -f "$dir/$DB" ] || die "no $dir/$DB (run dump first)"
  need kubectl tar shasum find
  refuse_cutover_egress "$NS" restore
  RESTORE_REPLICAS=$(kubectl get "deploy/$DEP" -n "$NS" -o jsonpath='{.spec.replicas}')
  RESTORE_REPLICAS=${RESTORE_REPLICAS:-1}
  [ "$RESTORE_REPLICAS" -ge 1 ] || RESTORE_REPLICAS=1
  image=$(kubectl get "deploy/$DEP" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')
  trap restore_state EXIT
  log "suspending Flux Kustomization $KS and stopping audiobookshelf"
  flux_suspend "$KS"
  kubectl scale "deploy/$DEP" -n "$NS" --replicas=0 >/dev/null
  kubectl wait --for=delete pod -l app.kubernetes.io/name=audiobookshelf -n "$NS" --timeout=120s >/dev/null
  kubectl delete pod "$HELPER" -n "$NS" --ignore-not-found --wait=true >/dev/null
  log "starting a helper pod on the config and metadata volumes (same image, same user as the app)"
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
        - {name: config, mountPath: /config}
        - {name: metadata, mountPath: /metadata}
  volumes:
    - name: config
      persistentVolumeClaim:
        claimName: config
    - name: metadata
      persistentVolumeClaim:
        claimName: metadata
EOF
  kubectl wait --for=condition=Ready "pod/$HELPER" -n "$NS" --timeout=180s >/dev/null
  log "emptying both volumes, then unpacking the copy (replaces any earlier restore)"
  kubectl exec -n "$NS" "$HELPER" -- find /config /metadata -mindepth 1 -delete
  # COPYFILE_DISABLE stops macOS tar from adding an AppleDouble "._" file.
  COPYFILE_DISABLE=1 tar -C "$dir" -cf "$dir/db.tar" "$DB"
  put_tar "$dir/db.tar" /config "$DB"
  rm -f "$dir/db.tar"
  put_tar "$dir/config.tar" /config migrations
  put_tar "$dir/metadata.tar" /metadata items authors backups
  want=$(awk -F= '$1 == "sqlite.sha256" { print $2 }' "$dir/summary.txt")
  got=$(kubectl exec -n "$NS" "$HELPER" -- sha256sum "/config/$DB" | cut -c1-16)
  [ "$want" = "$got" ] || die "database on the volume ($got) is not the dumped file ($want)"
  # shellcheck disable=SC2016  # $(...) is meant for the container's shell
  kubectl exec -n "$NS" "$HELPER" -- sh -c 'echo "volume database sha256 matches the dump: '"$got"'"; echo "metadata files: $(find /metadata -type f | wc -l)"; ls -la /config'
  log "restore finished; audiobookshelf starts when the trap scales it back up"
}

# DEV ONLY. The dev cluster cannot reach the NFS export, so copy a few of the
# smallest books into the dev hostPath volume at the same relative paths.
SAMPLE_CLEAN=0
sample_cleanup() {
  [ "$SAMPLE_CLEAN" = 1 ] || return 0
  kubectl delete namespace "$SAMPLE_NS" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  # The app was stopped while the files were copied: a running folder watcher
  # scanned half-written files and marked items missing (seen in the first run).
  log "resuming Flux and scaling audiobookshelf to $RESTORE_REPLICAS"
  flux_resume "$KS"
  kubectl scale "deploy/$DEP" -n "$NS" --replicas="$RESTORE_REPLICAS" >/dev/null
  kubectl rollout status "deploy/$DEP" -n "$NS" --timeout=300s >&2
}
cmd_sample() {
  local dir=${1:-} total=0 rel size image
  local -a rels=()
  [ -f "$dir/$DB" ] || die "no $dir/$DB (run dump first)"
  need kubectl ssh sqlite3
  kubectl get secret dev-ca -n cert-manager >/dev/null 2>&1 || die "refusing to run: this is not the dev cluster (no dev-ca secret)"
  : >"$dir/sample.txt"
  while IFS=$'\t' read -r size rel; do
    if [ $((total + size)) -le $((SAMPLE_MAX_MIB * 1048576)) ]; then
      total=$((total + size))
      rels+=("$rel")
      printf '%s\n' "$rel" >>"$dir/sample.txt"
    fi
  done < <(sqlite3 -readonly -separator $'\t' "$dir/$DB" "select size, relPath from libraryItems order by size, relPath limit 12")
  [ "${#rels[@]}" -gt 0 ] || die "nothing selected"
  log "sample: ${#rels[@]} books, $((total / 1048576)) MiB (budget $SAMPLE_MAX_MIB MiB); item folder names are in $dir/sample.txt"
  image=$(kubectl get "deploy/$DEP" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')
  RESTORE_REPLICAS=$(kubectl get "deploy/$DEP" -n "$NS" -o jsonpath='{.spec.replicas}')
  [ "${RESTORE_REPLICAS:-0}" -ge 1 ] || RESTORE_REPLICAS=1
  SAMPLE_CLEAN=1
  trap sample_cleanup EXIT
  log "suspending Flux Kustomization $KS and stopping audiobookshelf while the files are copied"
  flux_suspend "$KS"
  kubectl scale "deploy/$DEP" -n "$NS" --replicas=0 >/dev/null
  kubectl wait --for=delete pod -l app.kubernetes.io/name=audiobookshelf -n "$NS" --timeout=120s >/dev/null
  kubectl delete namespace "$SAMPLE_NS" --ignore-not-found --wait=true >/dev/null
  # A short-lived privileged namespace: the dev volume is a root-owned hostPath,
  # which a Pod Security `restricted` pod may not write to.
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
        - {name: lib, mountPath: /dest}
  volumes:
    - name: lib
      hostPath:
        path: $DEV_LIB_HOSTPATH
        type: DirectoryOrCreate
EOF
  kubectl wait --for=condition=Ready pod/sample -n "$SAMPLE_NS" --timeout=180s >/dev/null
  kubectl exec -n "$SAMPLE_NS" sample -- find /dest -mindepth 1 -delete
  src_run sudo -n tar -C "$SRC_LIB" -cf - -- "${rels[@]}" | kubectl exec -i -n "$SAMPLE_NS" sample -- tar -C /dest --no-same-owner -xf -
  # shellcheck disable=SC2016
  kubectl exec -n "$SAMPLE_NS" sample -- sh -c 'echo "files in the dev library volume: $(find /dest -type f | wc -l)"; du -sk /dest | cut -f1 | sed "s/^/KiB: /"'
}

# live_sessions <db>: sessions that have not expired yet, as JSON lines.
live_sessions() { sqlite3 -readonly -json "$1" "select * from sessions where expiresAt > strftime('%Y-%m-%d %H:%M:%f','now') order by 1"; }

# stable_rows <db> <table>: like rows, but without what the folder watcher rewrites
# when it re-reads a file from a different filesystem (inode, timestamps, scan
# stamps, also inside the audioFiles/libraryFiles JSON). Every other column and
# JSON field is kept, so one changed title, path, size or duration still shows.
stable_rows() {
  sqlite3 -readonly -json "$1" "select * from \"$2\" order by 1" | jq -S -c '
    def strip: walk(if type == "object" then del(.ino, .mtimeMs, .ctimeMs, .birthtimeMs, .addedAt, .updatedAt) else . end);
    def js: if type == "string" then (fromjson | strip) else . end;
    .[] | del(.ino, .mtime, .ctime, .birthtime, .lastScan, .lastScanVersion, .updatedAt)
    | (if has("libraryFiles") then .libraryFiles |= js else . end)
    | (if has("audioFiles") then .audioFiles |= js else . end)'
}

verify_cleanup() { rm -rf "$WORK"; }

# pod_db <out>: consistent copy of the database the copy's app is using.
pod_db() {
  local out=$1 a b n
  for n in 1 2 3 4 5; do
    a=$(kubectl exec -n "$NS" "deploy/$DEP" -- stat -c '%s %Y' "/config/$DB")
    kubectl exec -n "$NS" "deploy/$DEP" -- cat "/config/$DB" >"$out"
    b=$(kubectl exec -n "$NS" "deploy/$DEP" -- stat -c '%s %Y' "/config/$DB")
    if [ "$a" = "$b" ] && [ "${a%% *}" = "$(wc -c <"$out" | tr -d ' ')" ]; then return 0; fi
    sleep 2
  done
  die "the copy's database kept changing"
}

# jwt <secret-file> <user-id> <username>: HS256 token for 10 minutes, as the app's
# own temp access tokens (payload type=access). The secret is read from a file so it
# never appears in a process list.
jwt() {
  python3 -I -c '
import base64, hashlib, hmac, json, sys, time
secret = open(sys.argv[1], "rb").read().strip()
b = lambda d: base64.urlsafe_b64encode(d).rstrip(b"=")
now = int(time.time())
head = b(json.dumps({"alg": "HS256", "typ": "JWT"}, separators=(",", ":")).encode())
body = b(json.dumps({"userId": sys.argv[2], "username": sys.argv[3], "type": "access", "iat": now, "exp": now + 600}, separators=(",", ":")).encode())
msg = head + b"." + body
print((msg + b"." + b(hmac.new(secret, msg, hashlib.sha256).digest())).decode())
' "$@"
}

# copy_version: the copy's serverVersion through the Gateway. Retried for up to two
# minutes: right after a pod restart the first read once returned a body that was
# not the app's JSON, which ended verify at its first step. Each failed attempt logs
# the HTTP status it got.
copy_version() {
  local n out code ver
  for n in $(seq 1 24); do
    out=$(gw_curl -w '\n%{http_code}' "https://$FQDN/status" 2>/dev/null || true)
    code=${out##*$'\n'}
    ver=$(jq -r '.serverVersion // empty' 2>/dev/null <<<"${out%$'\n'*}" || true)
    if [ -n "$ver" ]; then
      printf '%s\n' "$ver"
      return 0
    fi
    log "attempt $n: /status through the Gateway is not the app's JSON yet (HTTP ${code:-none})"
    sleep 5
  done
  die "the copy never answered /status with JSON through the Gateway"
}

# BusyBox nc reports a connect timeout only after resolving the destination.
probe_egress() {
  # shellcheck disable=SC2016 # the script expands in the pod
  timeout 20 kubectl exec -n "$NS" "deploy/$DEP" -c audiobookshelf -- sh -c 'rc=0
    out=$(LC_ALL=C nc -vz -w 3 "$1" "$2" 2>&1) || rc=$?
    case "$rc:$out" in
      0:*) echo open ;;
      1:*"Operation timed out") echo closed ;;
      *) echo error ;;
    esac' _ "$1" "$2" </dev/null 2>/dev/null || echo error
}

cmd_verify() {
  VERIFY_REPORTED=0
  trap 'if [ "$VERIFY_REPORTED" = 0 ]; then echo "RESULT: verify aborted"; fi' EXIT
  source_validate_mode
  local dir=${1:-} k exp act t status_src status_dst live n rel id isfile ino arel sfile code sz tag libid total expected_total
  [ -f "$dir/summary.txt" ] || die "no $dir/summary.txt (run dump first)"
  [ -f "$dir/$DB" ] || die "no $dir/$DB (run dump first)"
  need kubectl ssh jq shasum awk python3 sqlite3 diff
  gw_setup "$FQDN"
  trap 'if [ "$VERIFY_REPORTED" = 0 ]; then echo "RESULT: verify aborted"; fi; verify_cleanup' EXIT

  echo "# version"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    source_check_exited audiobookshelf
    status_src=$(source_image_tag "$(source_image audiobookshelf)")
    check version.original-image-vs-dump "$(awk -F= '$1 == "server.version" { print $2 }' "$dir/summary.txt")" "${status_src#v}"
  else
    status_src=$(src_run docker exec audiobookshelf wget -qO- http://127.0.0.1/status | jq -r .serverVersion)
  fi
  kubectl rollout status "deploy/$DEP" -n "$NS" --timeout=300s >/dev/null
  status_dst=$(copy_version)
  if [ "$SOURCE_STOPPED" = 0 ]; then check version.copy-vs-original "$status_src" "$status_dst"; fi
  check version.copy-vs-dump "$(awk -F= '$1 == "server.version" { print $2 }' "$dir/summary.txt")" "$status_dst"

  echo "# the copy's database, read from the running pod, against the record made at dump time ($(cat "$dir/dumped-at.txt"))"
  pod_db "$WORK/copy.sqlite"
  summarize "$WORK/copy.sqlite" >"$WORK/copy-summary.txt"
  # The expected per-table hashes are recomputed from the dumped file in this run,
  # not read from summary.txt: two sqlite3 builds of the same version print the same
  # REAL value differently in -json output (seen here: the system and the nixpkgs
  # 3.54.0), so a hash recorded by one never matches a hash computed by the other.
  # The dumped file is tied to the record by its own SHA-256, and the counts, which
  # do not depend on the build, are compared with the record as well.
  check dump.file-sha256 "$(awk -F= '$1 == "sqlite.sha256" { print $2 }' "$dir/summary.txt")" "$(h16 <"$dir/$DB")"
  summarize "$dir/$DB" >"$WORK/dump-summary.txt"
  check dump.counts-vs-record "$(grep -E '^(integrity|count\.|auth\.|oidc\.)' "$dir/summary.txt" | h16)" \
    "$(grep -E '^(integrity|count\.|auth\.|oidc\.)' "$WORK/dump-summary.txt" | h16)"
  while IFS='=' read -r k exp; do
    # server.version is checked above; sessions is checked separately below, because
    # the app deletes expired login sessions at every start.
    case $k in sqlite.sha256 | metadata.* | config.* | server.version | count.sessions | sha.sessions | sha.books | sha.libraryItems) continue ;; esac
    act=$(awk -F= -v k="$k" '$1 == k { print substr($0, length(k) + 2) }' "$WORK/copy-summary.txt")
    check "$k" "$exp" "$act"
  done <"$WORK/dump-summary.txt"
  # Only the app's own start-up cleanup ("Cleaned up N expired sessions") changes the
  # sessions table: unexpired rows must be identical, removed rows must all be expired.
  check sessions.unexpired-rows-sha "$(live_sessions "$dir/$DB" | h16)" "$(live_sessions "$WORK/copy.sqlite" | h16)"
  echo "  sessions removed by the start-up cleanup (all expired, as the check above shows): $(( $(sq "$dir/$DB" "select count(*) from sessions") - $(sq "$WORK/copy.sqlite" "select count(*) from sessions") ))"
  # sample copies with the app stopped, so no scan runs; expect no touched items.
  # The stable_* hashes stay as a second line of defence (they ignore only fs-derived fields).
  for t in books libraryItems; do
    check "stable.$t(without fs-derived fields)" "$(stable_rows "$dir/$DB" "$t" | h16)" "$(stable_rows "$WORK/copy.sqlite" "$t" | h16)"
  done
  if [ -f "$dir/sample.txt" ]; then
    check "scan-touched-items" "0" \
      "$(comm -23 <(rows "$dir/$DB" libraryItems | sort) <(rows "$WORK/copy.sqlite" libraryItems | sort) | wc -l | tr -d ' ')"
  fi
  echo "# what a scan changed in the copy (empty means nothing): rows of the dumped database that differ in the copy"
  for t in $(tables "$dir/$DB"); do
    if [ "$(rows "$dir/$DB" "$t" | h16)" != "$(rows "$WORK/copy.sqlite" "$t" | h16)" ]; then
      echo "  table $t: $(diff <(rows "$dir/$DB" "$t") <(rows "$WORK/copy.sqlite" "$t") | grep -c '^<' || true) dumped rows differ or are gone"
    fi
  done
  check "copy.isMissing-items" "0" "$(sq "$WORK/copy.sqlite" 'select count(*) from libraryItems where isMissing=1')"

  echo "# the original's live database (fresh consistent copy), restricted to what was dumped; informational because the user keeps listening"
  fetch_live_db "$WORK/live.sqlite" 2>&1 | sed 's/^/  /' || die 'could not get a consistent copy of the live database'
  for t in libraries libraryFolders libraryItems books authors series bookSeries bookAuthors users mediaProgresses playbackSessions; do
    n=$(comm -23 <(rows "$dir/$DB" "$t" | sort) <(rows "$WORK/live.sqlite" "$t" | sort) | wc -l | tr -d ' ')
    live=$(sq "$WORK/live.sqlite" "select count(*) from \"$t\"")
    echo "  INFO $t: dumped rows now different or gone in the original=$n, live row count=$live (dump had $(awk -F= -v k="count.$t" '$1 == k { print $2 }' "$dir/summary.txt"))"
  done
  echo "  INFO oidc: methods=$(awk -F= '$1 == "auth.methods" { print $2 }' "$dir/summary.txt") issuer-host=$(awk -F= '$1 == "oidc.issuer-host" { print $2 }' "$dir/summary.txt")"

  echo "# through the Gateway (verified TLS, mode=$MODE)"
  check gw.ping "true" "$(gw_curl "https://$FQDN/ping" | jq -r .success)"
  check gw.status.app "audiobookshelf" "$(gw_curl "https://$FQDN/status" | jq -r .app)"
  check gw.status.isInit "true" "$(gw_curl "https://$FQDN/status" | jq -r .isInit)"
  check gw.login-page "200" "$(gw_curl -L -o /dev/null -w '%{http_code}' "https://$FQDN/login")"
  check gw.login-page-has-app "yes" "$(gw_curl -L "https://$FQDN/login" | grep -q -i audiobookshelf && echo yes || echo no)"

  echo "# websocket upgrade through the Gateway (socket.io)"
  act=$(gw_curl -i --http1.1 -m 4 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
    -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "https://$FQDN/socket.io/?EIO=4&transport=websocket" 2>/dev/null | head -1 | tr -d '\r' || true)
  echo "  first response line: $act"
  check gw.websocket-101 "101" "$(awk '{ print $2 }' <<<"$act")"

  echo "# authenticated API read on the copy (token signed locally for 10 minutes, kept only in $WORK, removed on exit, never printed)"
  (umask 077; sq "$WORK/copy.sqlite" "select json_extract(value,'\$.tokenSecret') from settings where key='server-settings'" >"$WORK/secret")
  id=$(sq "$WORK/copy.sqlite" "select id from users where type in ('root','admin') order by type='root' desc limit 1")
  (umask 077; printf 'Authorization: Bearer %s\n' "$(jwt "$WORK/secret" "$id" "$(sq "$WORK/copy.sqlite" "select username from users where id='$id'")")" >"$WORK/hdr")
  rm -f "$WORK/secret"
  check api.authenticated-status "200" "$(gw_curl -o /dev/null -w '%{http_code}' "https://$FQDN/api/libraries")"
  check api.libraries "$(awk -F= '$1 == "count.libraries" { print $2 }' "$dir/summary.txt")" "$(gw_curl "https://$FQDN/api/libraries" | jq '.libraries | length')"
  libid=$(gw_curl "https://$FQDN/api/libraries" | jq -r '.libraries[0].id')
  total=$(gw_curl "https://$FQDN/api/libraries/$libid/items?limit=1" | jq -r .total)
  expected_total=$(sq "$dir/$DB" "select count(*) from libraryItems where libraryId='$libid'")
  check api.library-item-total "$expected_total" "$total"
  check api.unauthenticated-rejected "401" "$(mv "$WORK/hdr" "$WORK/hdr.off"; gw_curl -o /dev/null -w '%{http_code}' "https://$FQDN/api/libraries"; mv "$WORK/hdr.off" "$WORK/hdr")"

  echo "# sample books: one audio file each, whole file and an HTTP Range, against the source file on the NFS export"
  if [ -f "$dir/sample.txt" ]; then
    while IFS= read -r rel; do
      IFS=$'\t' read -r id isfile ino arel < <(sqlite3 -readonly -separator $'\t' "$WORK/copy.sqlite" \
        "select li.id, li.isFile, json_extract(j.value,'\$.ino'), json_extract(j.value,'\$.metadata.relPath') from libraryItems li join books b on b.id=li.mediaId, json_each(b.audioFiles) j where li.relPath='${rel//\'/\'\'}' order by json_extract(j.value,'\$.index') limit 1")
      if [ "$isfile" = 1 ]; then sfile=$SRC_LIB/$rel; else sfile=$SRC_LIB/$rel/$arel; fi
      src_run sudo -n cat "$sfile" >"$WORK/src.bin"
      sz=$(wc -c <"$WORK/src.bin" | tr -d ' ')
      tag=$(printf %s "$rel" | h16)
      gw_curl -w '%{http_code}' "https://$FQDN/api/items/$id/file/$ino" >"$WORK/got.bin" || true
      code=$(tail -c 3 "$WORK/got.bin")
      head -c $(($(wc -c <"$WORK/got.bin") - 3)) "$WORK/got.bin" >"$WORK/body.bin"
      check "audio[$tag].status" "200" "$code"
      check "audio[$tag].sha256($sz bytes)" "$(h16 <"$WORK/src.bin")" "$(h16 <"$WORK/body.bin")"
      gw_curl -H 'Range: bytes=1000-5999' -w '%{http_code}' "https://$FQDN/api/items/$id/file/$ino" >"$WORK/got.bin" || true
      code=$(tail -c 3 "$WORK/got.bin")
      head -c $(($(wc -c <"$WORK/got.bin") - 3)) "$WORK/got.bin" >"$WORK/body.bin"
      check "audio[$tag].range-status" "206" "$code"
      check "audio[$tag].range-bytes" "$(tail -c +1001 "$WORK/src.bin" | head -c 5000 | h16)" "$(h16 <"$WORK/body.bin")"
      rm -f "$WORK/src.bin" "$WORK/got.bin" "$WORK/body.bin"
    done <"$dir/sample.txt"
  else
    echo 'INFO no dev sample: skipping scan-touched-items and whole-file and Range checks; check representative playback separately'
  fi
  rm -f "$WORK/hdr"

  # Prove the in-pod probe works locally before interpreting a blocked connection.
  local local_probe address_probe=not-probed name_probe=not-probed
  local_probe=$(probe_egress 127.0.0.1 8080)
  check audiobookshelf.net.local-probe open "$local_probe"
  if [ "$local_probe" = open ]; then
    address_probe=$(probe_egress 1.1.1.1 443)
    name_probe=$(probe_egress example.com 443)
  fi
  check audiobookshelf.net.public-address-is-blocked closed "$address_probe"
  check audiobookshelf.net.public-name-is-blocked closed "$name_probe"

  VERIFY_REPORTED=1
  if [ "$FAILS" -gt 0 ]; then echo "RESULT: $FAILS check(s) FAILED"; exit 1; fi
  echo "RESULT: all checks passed"
}

case ${1:-} in
  dump) source_dump cmd_dump "${2:-}" exited:audiobookshelf ;;
  restore) shift; cmd_restore "$@" ;;
  sample) shift; cmd_sample "$@" ;;
  verify) shift; cmd_verify "$@" ;;
  *) usage ;;
esac
