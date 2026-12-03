#!/usr/bin/env bash
# Miniflux migration: dump from docker-host (read-only), restore into the cluster
# KUBECONFIG points at, and verify the copy against the original.
#
#   MIGRATE_SOURCE_HOST=user@host miniflux.sh dump <dir>
#   miniflux.sh restore <dir>
#   MIGRATE_SOURCE_HOST=user@host miniflux.sh verify <dir>
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
# shellcheck source-path=SCRIPTDIR
. "$HERE/lib.sh"

NS=miniflux
KS=miniflux
DB_POD=miniflux-db-0
HOSTNAME_FQDN=miniflux.local.elmurphy.com
CURL_IMAGE=${CURL_IMAGE:-curlimages/curl:8.11.1}
COUNT_TABLES="entries feeds users categories enclosures"
KEY_DESC=migrate-verify

usage() { die "usage: $0 dump <dir> | restore <dir> | verify <dir>"; }

# SQL on the source (read-only SELECTs) and on the copy.
src_sql() { src_run docker exec miniflux-db psql -U miniflux -d miniflux -At -c "$1"; }
dst_sql() { kubectl exec -n "$NS" "$DB_POD" -- psql -U miniflux -d miniflux -At -c "$1"; }

counts() { # <sql-fn>
  local fn=$1 t
  for t in $COUNT_TABLES; do echo "$t=$("$fn" "select count(*) from $t")"; done
  echo "max_entry_id=$("$fn" "select coalesce(max(id),0) from entries")"
}

feeds_hash_sql="select md5(coalesce(string_agg(f.feed_url||chr(124)||f.title||chr(124)||c.title, chr(10) order by f.feed_url, f.title, c.title), '')) from feeds f join categories c on c.id=f.category_id"
entries_hash_sql() { echo "select md5(coalesce(string_agg(id||chr(124)||hash, chr(10) order by id), '')) from entries where id <= $1"; }

cmd_dump() {
  local dir=${1:-}
  [ -n "$dir" ] || usage
  need ssh
  mkdir -p "$dir"
  chmod 700 "$dir"
  log "dumping miniflux-db (read-only pg_dump) to $dir/miniflux.dump"
  src_run docker exec miniflux-db pg_dump -U miniflux -Fc miniflux >"$dir/miniflux.dump.part"
  mv "$dir/miniflux.dump.part" "$dir/miniflux.dump"
  chmod 600 "$dir/miniflux.dump"
  counts src_sql | sort >"$dir/counts-before.txt"
  src_sql "show server_version" >"$dir/server-version.txt"
  log "counts written:"
  cat "$dir/counts-before.txt"
}

# Always put the normal state back, including on failure.
restore_state() {
  log "resuming Flux and scaling the app to $RESTORE_REPLICAS"
  flux_resume "$KS"
  kubectl scale deploy/miniflux -n "$NS" --replicas="$RESTORE_REPLICAS" >/dev/null
  kubectl rollout status deploy/miniflux -n "$NS" --timeout=180s >&2
}

cmd_restore() {
  local dir=${1:-}
  [ -f "$dir/miniflux.dump" ] || die "no $dir/miniflux.dump"
  need kubectl
  RESTORE_REPLICAS=$(kubectl get deploy miniflux -n "$NS" -o jsonpath='{.spec.replicas}')
  RESTORE_REPLICAS=${RESTORE_REPLICAS:-1}
  trap restore_state EXIT
  log "suspending Flux Kustomization $KS and stopping the app"
  flux_suspend "$KS"
  kubectl scale deploy/miniflux -n "$NS" --replicas=0 >/dev/null
  kubectl wait --for=delete pod -l app.kubernetes.io/name=miniflux -n "$NS" --timeout=120s >/dev/null
  kubectl rollout status sts/miniflux-db -n "$NS" --timeout=180s >&2
  log "restoring into the database (single transaction, replaces existing objects)"
  kubectl exec -i -n "$NS" "$DB_POD" -- pg_restore -U miniflux -d miniflux \
    --single-transaction --clean --if-exists --no-owner --no-privileges <"$dir/miniflux.dump"
  log "restore finished"
}

# Containerised curl on the dev Docker network when it exists (the laptop cannot
# reach dev LoadBalancer addresses); plain curl otherwise.
WORK=
gw_setup() {
  GW_IP=$(kubectl get gateway internal -n gateway -o jsonpath='{.status.addresses[0].value}')
  [ -n "$GW_IP" ] || die "gateway internal has no address"
  WORK=$(mktemp -d)
  chmod 700 "$WORK"
  kubectl get secret dev-ca -n cert-manager -o jsonpath='{.data.ca\.crt}' 2>/dev/null | base64 -d >"$WORK/ca.crt" || true
  if [ -s "$WORK/ca.crt" ]; then
    export DOCKER_HOST=${DOCKER_HOST:-unix://$HOME/.orbstack/run/docker.sock}
    MODE=dev
  else
    MODE=host
  fi
}
# gw_curl [curl args...]: HTTPS to the Gateway with verified TLS. Optional header file in $WORK/hdr.
gw_curl() {
  local args=(-sS --max-time 20 --resolve "$HOSTNAME_FQDN:443:$GW_IP")
  if [ "$MODE" = dev ]; then
    [ -f "$WORK/hdr" ] && args+=(-H @/work/hdr)
    docker run --rm --name "home-infra-dev-verify-curl-$$" --network home-infra-dev \
      -v "$WORK:/work:ro" "$CURL_IMAGE" "${args[@]}" --cacert /work/ca.crt "$@"
  else
    [ -f "$WORK/hdr" ] && args+=(-H "@$WORK/hdr")
    curl "${args[@]}" "$@"
  fi
}

verify_cleanup() {
  dst_sql "delete from api_keys where description = '$KEY_DESC'" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}

cmd_verify() {
  local dir=${1:-} t exp act maxid u users uid tok hash body n sumf=0 sume=0
  [ -f "$dir/counts-before.txt" ] || die "no $dir/counts-before.txt"
  need kubectl ssh jq shasum openssl
  gw_setup
  trap verify_cleanup EXIT

  echo "# versions"
  check postgres-major "$(( $(src_sql 'show server_version_num') / 10000 ))" "$(( $(dst_sql 'show server_version_num') / 10000 ))"
  check miniflux-version "$(src_run docker exec miniflux /usr/bin/miniflux -version)" \
    "$(kubectl exec -n "$NS" deploy/miniflux -c miniflux -- /usr/bin/miniflux -version)"

  echo "# row counts: copy against the counts file written at dump time"
  while IFS='=' read -r t exp; do
    case $t in max_entry_id) act=$(dst_sql "select coalesce(max(id),0) from entries") ;; *) act=$(dst_sql "select count(*) from $t") ;; esac
    check "count.$t" "$exp" "$act"
  done <"$dir/counts-before.txt"
  echo "# original's live counts, for context only (it keeps fetching)"
  counts src_sql | tr '\n' ' '; echo

  echo "# content hashes"
  maxid=$(awk -F= '$1=="max_entry_id"{print $2}' "$dir/counts-before.txt")
  check feeds-hash "$(src_sql "$feeds_hash_sql")" "$(dst_sql "$feeds_hash_sql")"
  check "entries-hash(id<=$maxid)" "$(src_sql "$(entries_hash_sql "$maxid")")" "$(dst_sql "$(entries_hash_sql "$maxid")")"
  users=$(src_sql "select username from users order by id")
  n=0
  while IFS= read -r u; do
    n=$((n + 1))
    [[ $u =~ ^[A-Za-z0-9._-]+$ ]] || die "user #$n has a name the script will not pass to a shell"
    exp=$(src_run docker exec miniflux /usr/bin/miniflux -export-user-feeds "$u" | grep -v dateCreated | shasum -a 256 | cut -c1-16)
    act=$(kubectl exec -n "$NS" deploy/miniflux -c miniflux -- /usr/bin/miniflux -export-user-feeds "$u" | grep -v dateCreated | shasum -a 256 | cut -c1-16)
    check "opml-sha256.user$n" "$exp" "$act"
  done <<<"$users"

  echo "# through the Gateway (verified TLS, mode=$MODE)"
  body=$(gw_curl -w '\n%{http_code}' "https://$HOSTNAME_FQDN/healthcheck" | tr '\n' ' ')
  check healthcheck "OK 200" "${body% }"
  body=$(gw_curl -L "https://$HOSTNAME_FQDN/")
  check login-page-marker "yes" "$(grep -q 'action="/login"' <<<"$body" && echo yes || echo no)"

  echo "# authenticated API, copy only (temporary key per user, deleted afterwards)"
  for uid in $(dst_sql "select id from users order by id"); do
    tok=$(openssl rand -hex 32)
    hash=$(printf %s "$tok" | shasum -a 256 | cut -d' ' -f1)
    dst_sql "insert into api_keys (user_id, token_hash, description) values ($uid, decode('$hash','hex'), '$KEY_DESC')" >/dev/null
    (umask 077; printf 'X-Auth-Token: %s\n' "$tok" >"$WORK/hdr")
    check "api.me.user$uid" "$(dst_sql "select md5(username) from users where id=$uid")" \
      "$(gw_curl "https://$HOSTNAME_FQDN/v1/me" | jq -r .username | tr -d '\n' | openssl md5 | awk '{print $NF}')"
    n=$(gw_curl "https://$HOSTNAME_FQDN/v1/feeds" | jq length)
    sumf=$((sumf + n))
    n=$(gw_curl "https://$HOSTNAME_FQDN/v1/entries?limit=1" | jq .total)
    sume=$((sume + n))
    rm -f "$WORK/hdr"
  done
  dst_sql "delete from api_keys where description = '$KEY_DESC'" >/dev/null
  check "api.feeds-total" "$(awk -F= '$1=="feeds"{print $2}' "$dir/counts-before.txt")" "$sumf"
  check "api.entries-total(non-removed)" "$(dst_sql "select count(*) from entries where status <> 'removed'")" "$sume"

  if [ "$FAILS" -gt 0 ]; then echo "RESULT: $FAILS check(s) FAILED"; exit 1; fi
  echo "RESULT: all checks passed"
}

case ${1:-} in
  dump) shift; cmd_dump "$@" ;;
  restore) shift; cmd_restore "$@" ;;
  verify) shift; cmd_verify "$@" ;;
  *) usage ;;
esac
