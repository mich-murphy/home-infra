#!/usr/bin/env bash
# Pocket-ID migration: copy the data volume from docker-host (read-only), restore
# it into the cluster KUBECONFIG points at, and verify the copy.
#
#   pocket-id.sh capture <dir>  # before stopping the original
#   MIGRATE_SOURCE_HOST=user@host pocket-id.sh dump <dir>
#   pocket-id.sh restore <dir>
#   MIGRATE_SOURCE_HOST=user@host pocket-id.sh verify <dir>
#
# Dump method: one `sudo tar` stream of pocket-id.db, -wal, -shm and the other
# directories (not the 50 MB GeoLite2 file; see the manifests' notes). The source
# is never written to and never stopped. The database is in WAL mode and most of
# its content is in the -wal file, so the three files must be read together.
# SQLite documents that a WAL database is the db file plus its -wal, and that a
# copy taken while a transaction is active may be inconsistent
# (https://www.sqlite.org/wal.html, https://www.sqlite.org/howtocorrupt.html).
# So dump records size, mtime and checksum of all three files before and after
# the stream and retries until they are identical (no writer touched them while
# they were read), then opens the copy on this machine and runs
# PRAGMA integrity_check, which has to say "ok".
#
# The copy is compared by table: counts for all tables, content hashes for the
# tables that only change when an administrator edits something (STABLE below).
# Sessions, audit rows and the Francis actor tables drift on the original.
# SOURCE_STOPPED=1: capture the original's discovery and JWKS in a new dump
# directory while it is running, then stop pocket-id without removing it. Use
# that same directory for cold dump, restore and verify.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
# shellcheck source-path=SCRIPTDIR
. "$HERE/lib.sh"

NS=pocket-id
KS=pocket-id
DEPLOY=pocket-id
PVC=data
HELPER=pocket-id-restore
FQDN=pocket-id.local.elmurphy.com
SRC_DATA=/var/lib/docker/volumes/pocketid-data/_data
SRC_KEY=/etc/pocket-id/encryption-key
SRC_CONTAINER=pocket-id
DB_FILES="pocket-id.db pocket-id.db-wal pocket-id.db-shm"
TAR_ITEMS="$DB_FILES keys uploads .config .local"
STABLE="users oidc_clients webauthn_credentials user_authorized_oidc_clients api_keys kv user_groups user_groups_users custom_claims oidc_clients_allowed_api_permissions oidc_clients_allowed_apis oidc_clients_allowed_user_groups scim_service_providers apis api_permissions schema_migrations"

usage() { die "usage: $0 capture <dir> (before stopping the original) | dump <dir> | restore <dir> | verify <dir>"; }
h8() { shasum -a 256 | cut -c1-8; }

DISCOVERY_PATH=/.well-known/openid-configuration
JWKS_PATH=/.well-known/jwks.json

fetch_discovery() { curl -q -fsS -m 20 "https://$FQDN$DISCOVERY_PATH"; }
fetch_jwks() { curl -q -fsS -m 20 "https://$FQDN$JWKS_PATH"; }

# OIDC Discovery §3 and Pocket-ID v2.19.3 backend/internal/utils/jwk/utils.go.
# Reject empty, partial and multi-value JSON before consuming a capture.
valid_capture() {
  jq -es --arg issuer "https://$FQDN" --arg jwks "https://$FQDN$JWKS_PATH" '
    def text: type == "string" and length > 0;
    def texts: type == "array" and length > 0 and all(.[]; text);
    length == 1 and (.[0] | type == "object" and
      .issuer == $issuer and .jwks_uri == $jwks and
      (.authorization_endpoint | text) and (.token_endpoint | text) and
      (.response_types_supported | texts) and (.subject_types_supported | texts) and
      (.id_token_signing_alg_values_supported | texts))
  ' "$1/discovery.json" >/dev/null 2>&1 &&
    jq -es '
      def text: type == "string" and length > 0;
      def material: type == "string" and test("^[A-Za-z0-9_-]+$");
      length == 1 and (.[0].keys | type == "array" and length > 0 and
        (length == (map(.kid) | unique | length)) and all(.[];
          (.kid | text) and (.alg | text) and
          (has("d") or has("k") | not) and
          (if .kty == "RSA" then (.n | material) and (.e | material)
           elif .kty == "EC" then (.crv | text) and (.x | material) and (.y | material)
           elif .kty == "OKP" then (.crv | text) and (.x | material)
           else false end)))
    ' "$1/jwks.json" >/dev/null 2>&1
}

cmd_capture() (
  local dir=${1:-} stage
  [ -n "$dir" ] || usage
  source_validate_mode
  [ "$SOURCE_STOPPED" = 0 ] || die 'capture must run before stopping the original'
  need curl jq
  umask 077
  mkdir -p -- "$dir"
  [ -z "$(find "$dir" -mindepth 1 -maxdepth 1 -print -quit)" ] || die 'capture destination must be empty'
  stage=$(mktemp -d "$dir/.capture.XXXXXX")
  trap 'rm -rf -- "$stage"' EXIT
  if ! { fetch_discovery >"$stage/discovery.json" && fetch_jwks >"$stage/jwks.json" && valid_capture "$stage"; }; then
    die 'cannot capture valid original OIDC documents'
  fi
  mv -- "$stage" "$dir/oidc-capture"
  log 'captured original OIDC discovery and JWKS'
)

# Preserve the shared cold dump state guards and empty-directory requirement
# by staging the data separately from the pre-stop capture.
pocket_dump() (
  local dir=${1:-} stage
  source_validate_mode
  if [ "$SOURCE_STOPPED" = 0 ]; then cmd_dump "$dir"; return; fi
  [ -n "$dir" ] || usage
  need jq
  valid_capture "$dir/oidc-capture" || die 'cold dump requires valid captured OIDC documents (run capture before stopping the original)'
  [ -z "$(find "$dir" -mindepth 1 -maxdepth 1 ! -name oidc-capture -print -quit)" ] || die 'cold dump destination must contain only the OIDC capture'
  umask 077
  stage=$(mktemp -d "$dir/.dump.XXXXXX")
  trap 'rm -rf -- "$stage"' EXIT
  source_dump cmd_dump "$stage" "exited:$SRC_CONTAINER"
  mv -- "$stage"/* "$dir/"
)

# shellcheck disable=SC2016  # expanded by the remote shell
# Size, mtime and checksum of the three database files. Reads only.
src_state() {
  local stopped=$SOURCE_STOPPED
  # Always retry the whole state/tar/state sequence, not this read alone.
  # shellcheck disable=SC2086 # fixed member list
  SOURCE_STOPPED=1 src_framed sudo -n sh -c 'cd "$1" || exit; stopped=$2; shift 2
    for f do
      if [ "$stopped" = 1 ] && [ ! -e "$f" ]; then
        case "$f" in *-wal|*-shm) continue;; esac
      fi
      size=$(stat -c %s "$f") && sum=$(sha256sum <"$f") || exit 1
      if [ "$stopped" = 1 ]; then
        mtime=$(stat -c %.9Y "$f") || exit 1
        sha=${sum%% *}
      else
        mtime=$(stat -c %Y "$f") && sha=$(printf "%.16s" "$sum") || exit 1
      fi
      printf "%s %s %s %s\n" "$f" "$size" "$mtime" "$sha" || exit 1
    done
    printf "%s\n" .complete' _ "$SRC_DATA" "$stopped" $DB_FILES
}

# src_tar: the volume as one tar stream on stdout (read-only sudo tar).
src_tar() {
  if [ "$SOURCE_STOPPED" = 1 ]; then
    # shellcheck disable=SC2086 # fixed member list
    source_sqlite_files tar "$SRC_DATA" $TAR_ITEMS
    return
  fi
  # shellcheck disable=SC2086  # TAR_ITEMS is a word list
  src_run sudo -n tar -C "$SRC_DATA" -cf - $TAR_ITEMS
}

# analyze <tar> <out>: extract on this machine, run integrity_check, and write
# integrity=, count.<table>= for every table and sha.<table>= for STABLE tables.
analyze() {
  local tar=$1 out=$2 t d integ
  d=$(mktemp -d)
  chmod 700 "$d"
  tar -C "$d" -xf "$tar"
  integ=$(sqlite3 "$d/pocket-id.db" 'PRAGMA integrity_check;' | tr '\n' ' ' | sed 's/ $//')
  {
    echo "integrity=$integ"
    for t in $(sqlite3 "$d/pocket-id.db" "select name from sqlite_master where type='table' and name not like 'sqlite_%' order by 1"); do
      echo "count.$t=$(sqlite3 "$d/pocket-id.db" "select count(*) from \"$t\"")"
      case " $STABLE " in
        *" $t "*) echo "sha.$t=$(sqlite3 "$d/pocket-id.db" "select * from \"$t\"" | LC_ALL=C sort | shasum -a 256 | cut -c1-16)" ;;
      esac
    done
  } >"$out"
  rm -rf "$d"
}

cmd_dump() (
  local dest=${1:-} dir attempt before after f size mtime sha actual
  [ -n "$dest" ] || usage
  need ssh sqlite3 shasum tar awk python3
  umask 077
  mkdir -p "$dest"
  chmod 700 "$dest"
  dir=$(mktemp -d "$dest/.pocket-id.XXXXXX")
  trap 'rm -rf -- "$dir"' EXIT
  for attempt in 1 2 3 4 5; do
    log "attempt $attempt: recording size, mtime and checksum of the database, -wal and -shm"
    if before=$(src_state) && [ -n "$before" ] &&
      src_tar >"$dir/data.tar" 2>/dev/null && tar_complete "$dir/data.tar" 2>/dev/null &&
      tar -tf "$dir/data.tar" keys uploads .config .local >/dev/null 2>&1 &&
      after=$(src_state) && [ -n "$after" ] && [ "$before" = "$after" ]; then
      awk '$1 == "pocket-id.db" && $2 > 0 && NF == 4 { ok++ } END { exit ok != 1 }' <<<"$before" ||
        die 'incomplete source database state'
      while read -r f size mtime sha; do
        actual=$(tar -xOf "$dir/data.tar" "$f" 2>/dev/null | shasum -a 256) || die 'cannot read archived database member'
        [[ $size =~ ^[0-9]+$ && $mtime =~ ^[0-9]+([.][0-9]+)?$ && $sha =~ ^([0-9a-f]{16}|[0-9a-f]{64})$ && $actual == "$sha"* ]] ||
          die 'archived database member differs from source state'
      done <<<"$before"
      analyze "$dir/data.tar" "$dir/summary.txt"
      printf '%s\n' "$before" | awk '{ print $1 " size=" $2 " mtime=" $3 " sha256=" $4 }' >"$dir/source-files.txt"
      date -u +%Y-%m-%dT%H:%M:%SZ >"$dir/dumped-at.txt"
      shasum -a 256 "$dir/data.tar" | cut -c1-16 >"$dir/data.tar.sha256"
      log "dump consistent: the three files were identical before and after the stream. Recorded:"
      cat "$dir/source-files.txt" "$dir/summary.txt"
      grep -qx 'integrity=ok' "$dir/summary.txt" || die "integrity_check on the copy did not say ok"
      mv -- "$dir"/* "$dest/"
      exit 0
    fi
    [ "$SOURCE_STOPPED" = 0 ] || break
    log "a source read failed or the database changed during the copy; retrying"
  done
  die "could not read a consistent source archive; run dump again"
)

restore_state() {
  log "removing the helper pod, resuming Flux and scaling Pocket-ID to $RESTORE_REPLICAS"
  kubectl delete pod "$HELPER" -n "$NS" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  flux_resume "$KS"
  kubectl scale "deploy/$DEPLOY" -n "$NS" --replicas="$RESTORE_REPLICAS" >/dev/null
  kubectl rollout status "deploy/$DEPLOY" -n "$NS" --timeout=300s >&2
}

cmd_restore() {
  local dir=${1:-} image prep want got
  [ -f "$dir/data.tar" ] || die "no $dir/data.tar"
  need kubectl sqlite3 tar
  refuse_cutover_egress "$NS" restore
  prep=$(mktemp -d)
  chmod 700 "$prep"
  # The copy holds the original's Francis actor-host row. Pocket-ID treats a live
  # host row as another running instance and exits ("already one instance of
  # Pocket ID running", bootstrap.go, ErrClusterFull) until the row's 90 s health
  # deadline lapses. Remove it on this laptop copy only; the cascade clears the
  # host's actor rows, and the app registers itself again on start.
  tar -C "$prep" -xf "$dir/data.tar"
  sqlite3 "$prep/pocket-id.db" 'PRAGMA foreign_keys=ON; DELETE FROM francis_hosts;' >/dev/null
  sqlite3 "$prep/pocket-id.db" 'PRAGMA wal_checkpoint(TRUNCATE);' >/dev/null
  [ "$(sqlite3 "$prep/pocket-id.db" 'PRAGMA integrity_check;')" = ok ] || die "integrity_check failed after clearing the host rows"
  rm -f "$prep/pocket-id.db-shm" "$prep/pocket-id.db-wal"
  tar -C "$prep" -cf "$prep/prepared.tar" pocket-id.db keys uploads .config .local
  RESTORE_REPLICAS=$(kubectl get "deploy/$DEPLOY" -n "$NS" -o jsonpath='{.spec.replicas}')
  RESTORE_REPLICAS=${RESTORE_REPLICAS:-1}
  image=$(kubectl get "deploy/$DEPLOY" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')
  trap restore_state EXIT
  log "suspending Flux Kustomization $KS and stopping Pocket-ID"
  flux_suspend "$KS"
  kubectl scale "deploy/$DEPLOY" -n "$NS" --replicas=0 >/dev/null
  kubectl wait --for=delete pod -l app.kubernetes.io/name=pocket-id -n "$NS" --timeout=120s >/dev/null
  kubectl delete pod "$HELPER" -n "$NS" --ignore-not-found --wait=true >/dev/null
  log "starting a helper pod on the data volume (same image, same user 1000:1000)"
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
        - name: data
          mountPath: /app/data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: $PVC
EOF
  kubectl wait --for=condition=Ready "pod/$HELPER" -n "$NS" --timeout=180s >/dev/null
  log "emptying the data volume, then unpacking the copy (replaces any earlier restore)"
  kubectl exec -n "$NS" "$HELPER" -- find /app/data -mindepth 1 -delete
  kubectl exec -i -n "$NS" "$HELPER" -- tar -C /app/data --no-same-owner -xf - <"$prep/prepared.tar"
  want=$(shasum -a 256 "$prep/pocket-id.db" | cut -c1-16)
  rm -rf "$prep"
  got=$(kubectl exec -n "$NS" "$HELPER" -- sha256sum /app/data/pocket-id.db | cut -c1-16)
  check restore.pocket-id.db-sha256 "$want" "$got"
  [ "$FAILS" -eq 0 ] || die "the database on the volume differs from the one sent"
  # shellcheck disable=SC2016  # expanded inside the container
  kubectl exec -n "$NS" "$HELPER" -- sh -c 'ls -ln /app/data | tail -n +2 | awk "{print \$1, \$3\":\"\$4, \$5, \$9}"'
  log "restore finished; Pocket-ID starts when the trap scales it back up"
}

pod_name() { kubectl get pod -n "$NS" -l app.kubernetes.io/name=pocket-id --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}'; }

verify_cleanup() {
  rm -rf "$WORK"
}

key_matches() {
  if [ -n "$1" ] && [ "$1" != "$(shasum -a 256 </dev/null | cut -c1-64)" ] && [ "$1" = "$2" ]; then
    echo yes
  else
    echo no
  fi
}

probe_egress() {
  # shellcheck disable=SC2016 # the script expands in the pod
  timeout 20 kubectl exec -n "$NS" "$1" -- sh -c 'rc=0
    out=$(LC_ALL=C nc -vz -w 3 "$1" "$2" 2>&1) || rc=$?
    case "$rc:$out" in
      0:*) echo open ;;
      1:*"Operation timed out") echo closed ;;
      *) echo error ;;
    esac' _ "$2" "$3" </dev/null || echo error
}

cmd_verify() {
  local dir=${1:-} pod k exp act t src_key dst_key src_img dst_img tries documents capture_ok=yes
  local local_probe address_probe=not-tested name_probe=not-tested
  [ -f "$dir/summary.txt" ] || die "no $dir/summary.txt (run dump first)"
  need kubectl ssh jq shasum curl base64 sqlite3 awk
  gw_setup "$FQDN"
  trap verify_cleanup EXIT
  pod=$(pod_name)

  echo "# version"
  src_img=$(src_run docker inspect "$SRC_CONTAINER" --format '{{.Config.Image}}')
  dst_img=$(kubectl get pod "$pod" -n "$NS" -o jsonpath='{.spec.containers[0].image}')
  check version.image "$src_img" "$dst_img"
  check version.binary "$(kubectl exec -n "$NS" "$pod" -- /app/pocket-id version)" "pocket-id $(printf %s "$src_img" | sed 's/.*:v\([0-9.]*\)@.*/\1/')"

  echo '# ENCRYPTION_KEY: equality only'
  # Full SHA-256 digests are compared in memory; neither keys nor digests are logged.
  # shellcheck disable=SC2016
  src_key=$(src_run sudo -n sh -c 'tr -d "\n" < "$1" | sha256sum | cut -c1-64' _ "$SRC_KEY")
  dst_key=$(kubectl get secret pocket-id -n "$NS" -o jsonpath='{.data.ENCRYPTION_KEY}' | base64 -d | shasum -a 256 | cut -c1-64)
  check encryption-key.secret-equals-the-original yes "$(key_matches "$src_key" "$dst_key")"
  # shellcheck disable=SC2016  # expanded inside the pod
  check encryption-key.length-in-pod yes "$(kubectl exec -n "$NS" "$pod" -- sh -c 'if [ "${#ENCRYPTION_KEY}" = 64 ]; then echo yes; else echo no; fi')"
  # The Secret can be right while PID 1 holds another value.
  # shellcheck disable=SC2016  # expanded inside the pod
  dst_key=$(kubectl exec -n "$NS" "$pod" -- sh -c 'tr "\0" "\n" </proc/1/environ | sed -n "s/^ENCRYPTION_KEY=//p" | tr -d "\n" | sha256sum | cut -c1-64')
  check encryption-key.running-process-equals-the-original yes "$(key_matches "$src_key" "$dst_key")"
  unset src_key dst_key

  echo "# OIDC discovery and JWKS through the Gateway (verified TLS, mode=$MODE)"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    documents="$dir/oidc-capture"
    valid_capture "$documents" || capture_ok=no
    check oidc.capture-valid yes "$capture_ok"
  else
    documents=$WORK
    fetch_discovery >"$documents/discovery.json"
    fetch_jwks >"$documents/jwks.json"
  fi
  if [ "$capture_ok" = yes ]; then
    verify_documents "$documents"
  fi
  # Why this matters: the JWKS is built from the private signing key in the kv
  # table (jwt_private_key.json), which is AES-GCM encrypted with a key derived
  # from ENCRYPTION_KEY and the instance id (backend/internal/utils/jwk/utils.go,
  # key_provider_database.go at v2.19.3). A wrong key makes Decrypt fail and the
  # process exits at start-up; so a running copy that serves the same public key
  # proves the private key was decrypted with the right value. It does not prove
  # the session key or the encrypted columns are intact; the row hashes cover those.

  echo "# database: copy read from the running pod, against the record made at dump time ($(cat "$dir/dumped-at.txt"))"
  tries=0
  while :; do
    tries=$((tries + 1))
    # shellcheck disable=SC2086  # DB_FILES is a word list
    kubectl exec -n "$NS" "$pod" -- tar -C /app/data -cf - $DB_FILES >"$WORK/copy.tar"
    analyze "$WORK/copy.tar" "$WORK/copy-summary.txt"
    grep -qx 'integrity=ok' "$WORK/copy-summary.txt" && break
    [ "$tries" -lt 3 ] || break
  done
  while IFS='=' read -r k exp; do
    t=${k#*.}
    act=$(awk -F= -v k="$k" '$1 == k { print substr($0, length(k) + 2) }' "$WORK/copy-summary.txt")
    case $k in
      integrity) check "db.integrity_check" "$exp" "$act" ;;
      sha.*) check "db.$k(content)" "$exp" "$act" ;;
      count.*)
        case " $STABLE " in
          *" $t "*) check "db.$k" "$exp" "$act" ;;
          *) printf 'INFO %-34s dump=%s copy=%s (drifting table)\n' "db.$k" "$exp" "$act" ;;
        esac ;;
    esac
  done <"$dir/summary.txt"

  if [ "$SOURCE_STOPPED" = 0 ]; then live_database_context "$dir"; fi

  echo "# through the Gateway"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    source_check_exited "$SRC_CONTAINER"
    check gw.healthz 204 "$(gw_curl -o /dev/null -w '%{http_code}' "https://$FQDN/healthz")"
  else
    check gw.healthz "$(curl -sS -m 20 -o /dev/null -w '%{http_code}' "https://$FQDN/healthz")" "$(gw_curl -o /dev/null -w '%{http_code}' "https://$FQDN/healthz")"
  fi
  check gw.login-page "200" "$(gw_curl -o /dev/null -w '%{http_code}' "https://$FQDN/login")"
  check gw.unauthenticated-api "401" "$(gw_curl -o /dev/null -w '%{http_code}' "https://$FQDN/api/users")"

  echo '# internet isolation from the app pod (only a connect timeout counts as blocked)'
  local_probe=$(probe_egress "$pod" 127.0.0.1 1411)
  check pocket-id.net.local-probe open "$local_probe"
  if [ "$local_probe" = open ]; then
    address_probe=$(probe_egress "$pod" 1.1.1.1 443)
    name_probe=$(probe_egress "$pod" example.com 443)
  fi
  check pocket-id.net.public-address-is-blocked closed "$address_probe"
  check pocket-id.net.public-name-is-blocked closed "$name_probe"

  echo "# one authenticated read on the copy, through the documented one-time access token (CLI in the pod, then the public exchange endpoint)"
  # The token is written only to the copy's database, valid one hour, and consumed by the exchange.
  # No setting, secret or manifest is changed. Neither the token nor the cookie is printed.
  authenticated_read "$pod" "$dir"

  if [ "$FAILS" -gt 0 ]; then echo "RESULT: $FAILS check(s) FAILED"; exit 1; fi
  echo "RESULT: all checks passed"
}

verify_documents() {
  local documents=$1 k exp act kid_s kid_d
  gw_curl -f "https://$FQDN$DISCOVERY_PATH" | jq -S . >"$WORK/oidc-dst.json"
  for k in $(jq -r 'keys[]' "$documents/discovery.json" "$WORK/oidc-dst.json" | sort -u); do
    exp=$(jq -S -c --arg k "$k" '.[$k]' "$documents/discovery.json")
    act=$(jq -S -c --arg k "$k" '.[$k]' "$WORK/oidc-dst.json")
    if [ "$k" = issuer ]; then check "oidc.$k" "$exp" "$act"; else check "oidc.$k" "$(printf %s "$exp" | h8)" "$(printf %s "$act" | h8)"; fi
  done

  echo '# JWKS: key ids and public key material'
  gw_curl -f "https://$FQDN$JWKS_PATH" >"$WORK/jwks-dst.json"
  kid_s=$(jq -r '[.keys[].kid] | sort | join(",")' "$documents/jwks.json")
  kid_d=$(jq -r '[.keys[].kid] | sort | join(",")' "$WORK/jwks-dst.json")
  check jwks.kids "$kid_s" "$kid_d"
  check jwks.key-material "$(jq -S -c '.keys | sort_by(.kid)' "$documents/jwks.json" | h8)" "$(jq -S -c '.keys | sort_by(.kid)' "$WORK/jwks-dst.json" | h8)"
}

live_database_context() {
  local dir=$1 k t
  echo "# the original's live values for the drifting tables, for context (read from a fresh read-only stream)"
  src_tar >"$WORK/live.tar"
  analyze "$WORK/live.tar" "$WORK/live-summary.txt"
  # shellcheck disable=SC2013  # table names have no spaces
  for k in $(awk -F= '$1 ~ /^count\./ { print $1 }' "$WORK/live-summary.txt"); do
    t=${k#count.}
    case " $STABLE " in *" $t "*) continue ;; esac
    printf 'INFO live source %-40s dump=%s now=%s\n' "$k" "$(awk -F= -v k="$k" '$1 == k { print $2 }' "$dir/summary.txt")" "$(awk -F= -v k="$k" '$1 == k { print $2 }' "$WORK/live-summary.txt")"
  done
  # shellcheck disable=SC2013
  for k in $(awk -F= '$1 ~ /^sha\./ { print $1 }' "$dir/summary.txt"); do
    if [ "$(grep "^$k=" "$dir/summary.txt")" != "$(grep "^$k=" "$WORK/live-summary.txt")" ]; then
      echo "INFO the original's $k differs from the dump (an administrator edited it since)"
    fi
  done
}

authenticated_read() {
  local pod=$1 dir=$2 d admin out tok cookie total
  d=$(mktemp -d)
  chmod 700 "$d"
  tar -C "$d" -xf "$WORK/copy.tar"
  admin=$(sqlite3 "$d/pocket-id.db" "select username from users where is_admin=1 and disabled=0 order by created_at limit 1")
  rm -rf "$d"
  if [ -z "$admin" ]; then
    check gw.authenticated-read "an admin user" "none found"
    return 0
  fi
  out=$(kubectl exec -n "$NS" "$pod" -- /app/pocket-id one-time-access-token "$admin" 2>/dev/null || true)
  tok=$(printf '%s\n' "$out" | sed -n 's#.*/lc/\([A-Za-z0-9_-]*\).*#\1#p' | head -1)
  admin=
  if [ -z "$tok" ]; then
    check gw.authenticated-read "token created" "no token"
    return 0
  fi
  cookie=$(gw_curl -X POST -D - -o /dev/null "https://$FQDN/api/one-time-access-token/$tok" | tr -d '\r' |
    sed -n 's/^[Ss]et-[Cc]ookie: \(\(__Host-\)\?access_token=[^;]*\).*/\1/p' | head -1)
  tok=
  if [ -z "$cookie" ]; then
    check gw.authenticated-read "session cookie" "none"
    return 0
  fi
  (umask 077; printf 'Cookie: %s\n' "$cookie" >"$WORK/hdr")
  cookie=
  total=$(gw_curl "https://$FQDN/api/users?pagination%5Blimit%5D=1" | jq -r '.pagination.totalItems // "error"')
  rm -f "$WORK/hdr"
  check gw.authenticated.user-count "$(awk -F= '$1 == "count.users" { print $2 }' "$dir/summary.txt")" "$total"
}

case ${1:-} in
  capture) shift; cmd_capture "$@" ;;
  dump) shift; pocket_dump "$@" ;;
  restore) shift; cmd_restore "$@" ;;
  verify) shift; source_verify cmd_verify "$@" ;;
  *) usage ;;
esac
