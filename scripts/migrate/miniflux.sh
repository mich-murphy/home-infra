#!/usr/bin/env bash
# Miniflux migration: dump from docker-host (read-only), restore into the cluster
# KUBECONFIG points at, and verify the copy against the original.
#
#   MIGRATE_SOURCE_HOST=user@host miniflux.sh dump <dir>
#   miniflux.sh restore <dir>
#   MIGRATE_SOURCE_HOST=user@host miniflux.sh verify <dir>
# SOURCE_STOPPED=1: stop miniflux, do not remove it; keep miniflux-db running
# for dump and verify.
# Miniflux 2.3.6 exports feeds in parsing_error_count order, which can differ
# on the offline copy and has no tie-breaker. Compare all OPML content except
# the creation timestamp and the order of feeds within each category.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
# shellcheck source-path=SCRIPTDIR
. "$HERE/lib.sh"

NS=miniflux
KS=miniflux
DB_POD=miniflux-db-0
HOSTNAME_FQDN=miniflux.local.elmurphy.com
COUNT_TABLES="entries feeds users categories enclosures"
KEY_DESC=migrate-verify

usage() { die "usage: $0 dump <dir> | restore <dir> | verify <dir>"; }

# SQL on the source (read-only SELECTs) and on the copy.
src_sql() { src_run docker exec -e 'PGOPTIONS=-c default_transaction_read_only=on' miniflux-db psql -U miniflux -d miniflux -At -c "$1"; }
dst_sql() { kubectl exec -n "$NS" "$DB_POD" -- psql -U miniflux -d miniflux -At -c "$1"; }

# Let SQL itself emit the marker, after all rows have been printed.
dump_sql() {
  src_framed docker exec -e 'PGOPTIONS=-c default_transaction_read_only=on' miniflux-db \
    psql -X -v ON_ERROR_STOP=1 -U miniflux -d miniflux -At -c "$1; select '.complete';"
}

counts() { # <sql-fn>
  local fn=$1 t n
  for t in $COUNT_TABLES; do
    n=$("$fn" "select count(*) from $t") && [[ $n =~ ^[0-9]+$ ]] || return 1
    printf '%s=%s\n' "$t" "$n"
  done
  n=$("$fn" "select coalesce(max(id),0) from entries") && [[ $n =~ ^[0-9]+$ ]] || return 1
  printf 'max_entry_id=%s\n' "$n"
}

feeds_hash_sql="select md5(coalesce(string_agg(f.feed_url||chr(124)||f.title||chr(124)||c.title, chr(10) order by f.feed_url, f.title, c.title), '')) from feeds f join categories c on c.id=f.category_id"
entries_hash_sql() { echo "select md5(coalesce(string_agg(id||chr(124)||hash, chr(10) order by id), '')) from entries where id <= $1"; }

cmd_dump() (
  local dest=${1:-} dir version
  [ -n "$dest" ] || usage
  need ssh pg_restore
  umask 077
  mkdir -p "$dest"
  chmod 700 "$dest"
  dir=$(mktemp -d "$dest/.miniflux.XXXXXX")
  trap 'rm -rf -- "$dir"' EXIT
  log 'dumping miniflux-db (read-only pg_dump)'
  src_capture "$dir/miniflux.dump" docker exec -e 'PGOPTIONS=-c default_transaction_read_only=on' \
    miniflux-db pg_dump -U miniflux -Fc miniflux || die 'could not read source PostgreSQL dump'
  # Read the whole archive without connecting to a database; --list only reads the TOC.
  pg_restore --file=/dev/null "$dir/miniflux.dump" 2>/dev/null ||
    die 'dump is unreadable by pg_restore (use PostgreSQL 19 tools for this source)'
  counts dump_sql | sort >"$dir/counts-before.txt" || die 'could not read source counts'
  version=$(dump_sql 'show server_version') && [ -n "$version" ] || die 'could not read source server version'
  printf '%s\n' "$version" >"$dir/server-version.txt"
  log 'counts written:'
  grep -v '^max_entry_id=' "$dir/counts-before.txt"
  mv -- "$dir"/* "$dest/"
)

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
  refuse_cutover_egress "$NS" restore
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

verify_cleanup() {
  dst_sql "delete from api_keys where description = '$KEY_DESC'" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}

check_digest() {
  local name=$1 exp=$2 act=$3
  if [ "$exp" != "$act" ] && [ "${exp:0:12}" = "${act:0:12}" ]; then
    check "$name" "${exp:0:12}" different
  else
    check "$name" "${exp:0:12}" "${act:0:12}"
  fi
}

# Miniflux v2.3.6: internal/reader/opml/{handler,serializer,opml}.go.
# Keep category order, multiplicity, parentage, and every exported attribute.
# With no timestamp or ordering differences, any content change still fails.
canonical_opml() {
  python3 -I -c '
import json, sys, xml.etree.ElementTree as ET
root = ET.parse(sys.stdin).getroot()
head, body = root.find("head"), root.find("body")
if root.tag != "opml" or head is None or body is None:
    raise ValueError("invalid OPML structure")
dates = head.findall("dateCreated")
if len(dates) != 1:
    raise ValueError("invalid OPML date")
dates[0].text = ""
def node(e):
    children = [node(c) for c in e]
    if e in body and e.tag == "outline":
        children.sort(key=json.dumps)
    return [e.tag, sorted(e.attrib.items()), e.text if len(e) == 0 else (e.text or "").strip(), (e.tail or "").strip(), children]
print(json.dumps(node(root)))' 2>/dev/null
}

verify_exit() {
  local rc=$1
  [ -z "$WORK" ] || verify_cleanup
  [ "$reported" = 1 ] || echo 'RESULT: verify aborted'
  exit "$rc"
}

# BusyBox nc reports a connect timeout only after resolving the destination.
probe_egress() {
  # shellcheck disable=SC2016 # the script expands in the pod
  timeout 20 kubectl exec -n "$NS" deploy/miniflux -c miniflux -- sh -c 'rc=0
    out=$(LC_ALL=C nc -vz -w 3 "$1" "$2" 2>&1) || rc=$?
    case "$rc:$out" in
      0:*) echo open ;;
      1:*"Operation timed out") echo closed ;;
      *) echo error ;;
    esac' _ "$1" "$2" </dev/null 2>/dev/null || echo error
}

cmd_verify() (
  reported=0
  trap 'verify_exit "$?"' EXIT
  source_validate_mode
  local dir=${1:-} t exp act maxid u users uid tok hash body n sumf=0 sume=0 api_user=0
  [ -f "$dir/counts-before.txt" ] || die "no $dir/counts-before.txt"
  need kubectl ssh jq shasum openssl python3
  gw_setup "$HOSTNAME_FQDN"

  echo "# versions"
  check postgres-major "$(( $(src_sql 'show server_version_num') / 10000 ))" "$(( $(dst_sql 'show server_version_num') / 10000 ))"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    source_check_exited miniflux
    exp=$(source_image_tag "$(source_image miniflux)")
    act=$(kubectl exec -n "$NS" deploy/miniflux -c miniflux -- /usr/bin/miniflux -version)
    check miniflux-version "${exp#v}" "${act#v}"
  else
    check miniflux-version "$(src_run docker exec miniflux /usr/bin/miniflux -version)" \
      "$(kubectl exec -n "$NS" deploy/miniflux -c miniflux -- /usr/bin/miniflux -version)"
  fi

  echo "# row counts: copy against the counts file written at dump time"
  while IFS='=' read -r t exp; do
    case $t in max_entry_id) act=$(dst_sql "select coalesce(max(id),0) from entries") ;; *) act=$(dst_sql "select count(*) from $t") ;; esac
    if [ "$t" = max_entry_id ]; then
      check "count.$t" equal "$(if [ "$exp" = "$act" ]; then echo equal; else echo different; fi)"
    else
      check "count.$t" "$exp" "$act"
    fi
  done <"$dir/counts-before.txt"
  echo "# original's live counts, for context only (it keeps fetching)"
  local live_counts
  live_counts=$(counts src_sql 2>/dev/null) || die 'could not read live source counts'
  printf '%s\n' "$live_counts" | awk '!/^max_entry_id=/' | tr '\n' ' '; echo

  echo "# content hashes"
  maxid=$(awk -F= '$1=="max_entry_id"{print $2}' "$dir/counts-before.txt")
  exp=$(src_sql "$feeds_hash_sql")
  act=$(dst_sql "$feeds_hash_sql")
  check_digest feeds-hash "$exp" "$act"
  exp=$(src_sql "$(entries_hash_sql "$maxid")")
  act=$(dst_sql "$(entries_hash_sql "$maxid")")
  check_digest entries-hash.at-dump-cutoff "$exp" "$act"
  users=$(src_sql "select username from users order by id")
  n=0
  while IFS= read -r u; do
    n=$((n + 1))
    [[ $u =~ ^[A-Za-z0-9._-]+$ ]] || die "user #$n has a name the script will not pass to a shell"
    if [ "$SOURCE_STOPPED" = 1 ]; then
      # The original cannot render OPML, but the running DB can supply the URLs.
      exp=$(src_sql "select f.feed_url from feeds f join users u on u.id=f.user_id where u.username='$u'" | LC_ALL=C sort | shasum -a 256 | cut -c1-12)
      act=$(kubectl exec -n "$NS" deploy/miniflux -c miniflux -- /usr/bin/miniflux -export-user-feeds "$u" |
        python3 -I -c 'import sys, xml.etree.ElementTree as ET; root=ET.parse(sys.stdin).getroot(); assert root.tag == "opml" and root.find("body") is not None; [print(node.attrib["xmlUrl"]) for node in root.iter("outline") if "xmlUrl" in node.attrib]' 2>/dev/null |
        LC_ALL=C sort | shasum -a 256 | cut -c1-12) || act=unreadable
      check "opml-feed-urls.user$n" "$exp" "$act"
    else
      exp=$(src_run docker exec miniflux /usr/bin/miniflux -export-user-feeds "$u" 2>/dev/null | canonical_opml | shasum -a 256) || exp=source-unreadable
      act=$(kubectl exec -n "$NS" deploy/miniflux -c miniflux -- /usr/bin/miniflux -export-user-feeds "$u" 2>/dev/null | canonical_opml | shasum -a 256) || act=copy-unreadable
      check_digest "opml-sha256.user$n" "$exp" "$act"
    fi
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
    api_user=$((api_user + 1))
    exp=$(dst_sql "select md5(username) from users where id=$uid")
    act=$(gw_curl "https://$HOSTNAME_FQDN/v1/me" | jq -r .username | tr -d '\n' | openssl md5 | awk '{print $NF}')
    check "api.me.user$api_user" equal "$(if [ "$exp" = "$act" ] && [ -n "$exp" ]; then echo equal; else echo different; fi)"
    n=$(gw_curl "https://$HOSTNAME_FQDN/v1/feeds" | jq length)
    sumf=$((sumf + n))
    n=$(gw_curl "https://$HOSTNAME_FQDN/v1/entries?limit=1" | jq .total)
    sume=$((sume + n))
    rm -f "$WORK/hdr"
  done
  dst_sql "delete from api_keys where description = '$KEY_DESC'" >/dev/null
  check "api.feeds-total" "$(awk -F= '$1=="feeds"{print $2}' "$dir/counts-before.txt")" "$sumf"
  check "api.entries-total(non-removed)" "$(dst_sql "select count(*) from entries where status <> 'removed'")" "$sume"

  # Prove the in-pod probe works locally before interpreting a blocked connection.
  local local_probe address_probe=not-probed name_probe=not-probed
  local_probe=$(probe_egress 127.0.0.1 8080)
  check miniflux.net.local-probe open "$local_probe"
  if [ "$local_probe" = open ]; then
    address_probe=$(probe_egress 1.1.1.1 443)
    name_probe=$(probe_egress example.com 443)
  fi
  check miniflux.net.public-address-is-blocked closed "$address_probe"
  check miniflux.net.public-name-is-blocked closed "$name_probe"

  reported=1
  if [ "$FAILS" -gt 0 ]; then echo "RESULT: $FAILS check(s) FAILED"; exit 1; fi
  echo "RESULT: all checks passed"
)

case ${1:-} in
  dump) source_dump cmd_dump "${2:-}" exited:miniflux running:miniflux-db ;;
  restore) shift; cmd_restore "$@" ;;
  verify) shift; cmd_verify "$@" ;;
  *) usage ;;
esac
