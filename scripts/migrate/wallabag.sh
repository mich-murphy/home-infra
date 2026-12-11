#!/usr/bin/env bash
# Wallabag migration: dump from docker-host (read-only), restore into the cluster
# KUBECONFIG points at, and verify the copy against the original.
#
#   MIGRATE_SOURCE_HOST=user@host wallabag.sh dump <dir>
#   wallabag.sh restore <dir>
#   MIGRATE_SOURCE_HOST=user@host wallabag.sh verify <dir>
# SOURCE_STOPPED=1: stop wallabag, do not remove it; keep wallabag-mariadb
# running for dump and verify. Redis is not read.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
# shellcheck source-path=SCRIPTDIR
. "$HERE/lib.sh"

NS=wallabag
KS=wallabag
DB_POD=wallabag-db-0
HOSTNAME_FQDN=wallabag.local.elmurphy.com
IMAGES_DIR=/var/www/wallabag/web/assets/images
SRC_IMAGES=/var/lib/docker/volumes/wallabag-data/_data
CLIENT_ID=migrate-verify

usage() { die "usage: $0 dump <dir> | restore <dir> | verify <dir>"; }

# SQL runs inside the database container, which holds the root password in its
# own environment, so no credential reaches this script or the terminal.
# The statement is passed as $1 to sh -c, which needs no quoting.
# shellcheck disable=SC2016  # $MYSQL_ROOT_PASSWORD and $1 must expand inside the container shell
SQL_CMD='exec mariadb -uroot -p"$MYSQL_ROOT_PASSWORD" -N -B wallabag -e "$1"'
src_sql() { src_run docker exec wallabag-mariadb sh -c "$SQL_CMD" _ "$1"; }
dst_sql() { kubectl exec -n "$NS" "$DB_POD" -- sh -c "$SQL_CMD" _ "$1"; }

# Let SQL itself emit the marker, after all rows have been printed.
dump_sql() { src_framed docker exec wallabag-mariadb sh -c "$SQL_CMD" _ "$1; select '.complete';"; }

counts() { # <sql-fn>
  local fn=$1 t tables n
  tables=$("$fn" "select table_name from information_schema.tables where table_schema='wallabag' order by 1") && [ -n "$tables" ] || return 1
  while IFS= read -r t; do
    [[ $t =~ ^[a-zA-Z0-9_]+$ ]] || return 1
    n=$("$fn" "select count(*) from $t") && [[ $n =~ ^[0-9]+$ ]] || return 1
    printf '%s=%s\n' "$t" "$n"
  done <<<"$tables"
  n=$("$fn" "select coalesce(max(id),0) from wallabag_entry") && [[ $n =~ ^[0-9]+$ ]] || return 1
  printf 'max_entry_id=%s\n' "$n"
}

GC="set session group_concat_max_len=100000000;"
# Hashes use columns a user does not change by reading (not starred/archived
# flags, last_login, updated_at), so they hold against the live original.
entry_hash_sql() { printf '%s\n' "$GC select md5(coalesce(group_concat(concat_ws('|',id,user_id,url,hashed_url,created_at,md5(title),md5(content)) order by id separator '\n'),'')) from wallabag_entry where id <= $1"; }
user_hash_sql="$GC select md5(coalesce(group_concat(concat_ws('|',id,username,email,md5(password),roles,created_at) order by id separator '\n'),'')) from wallabag_user"
tag_hash_sql="$GC select md5(coalesce(group_concat(concat_ws('|',id,label,slug) order by id separator '\n'),'')) from wallabag_tag"
migr_hash_sql="$GC select md5(coalesce(group_concat(concat_ws('|',version,executed_at) order by version separator '\n'),'')) from migration_versions"

dump_images() {
  local dir=$1 listing n attempt tries
  local read_cmd tar_cmd
  # GNU bash on the source host, BusyBox sh inside the Wallabag container.
  # NUL-delimited names count correctly even when a name contains a newline.
  # shellcheck disable=SC2016 # expanded on the source side
  local count_cmd='set -o pipefail || exit 1
    cd "$1" || exit 1
    find . -mindepth 1 -maxdepth 1 ! -name .gitkeep -print0 | tr -cd "\000" | wc -c || exit 1
    printf "%s\n" .complete'
  if [ "$SOURCE_STOPPED" = 1 ]; then
    read_cmd=(sudo -n bash -c "$count_cmd" _ "$SRC_IMAGES")
    tar_cmd=(sudo -n tar -C "$SRC_IMAGES" -cf - .)
  else
    read_cmd=(docker exec wallabag sh -c "$count_cmd" _ "$IMAGES_DIR")
    tar_cmd=(docker exec wallabag tar -C "$IMAGES_DIR" -cf - .)
  fi
  tries=$(src_tries)
  for ((attempt = 1; attempt <= tries; attempt++)); do
    if listing=$(SOURCE_STOPPED=1 src_framed "${read_cmd[@]}") && [[ $listing =~ ^[[:blank:]]*([0-9]+)[[:blank:]]*$ ]]; then
      n=${BASH_REMATCH[1]}
      if [ "$n" -eq 0 ]; then
        rm -f -- "$dir/images.tar" || return 1
        log 'images volume is empty; nothing to archive'
        return 0
      fi
      log "images volume has $n entries; archiving"
      if SOURCE_STOPPED=1 src_capture "$dir/images.tar" "${tar_cmd[@]}" &&
        tar_complete "$dir/images.tar" 2>/dev/null &&
        python3 -I -c 'import sys, tarfile
with tarfile.open(sys.argv[1], "r:") as archive:
    roots = {m.name.removeprefix("./").split("/", 1)[0] for m in archive}
    sys.exit(len(roots - {"", ".", ".gitkeep"}) != int(sys.argv[2]))' "$dir/images.tar" "$n" 2>/dev/null; then
        return 0
      fi
    fi
    if [ "$attempt" -lt "$tries" ]; then sleep 2; fi
  done
  return 1
}

cmd_dump() (
  local dest=${1:-} dir version
  [ -n "$dest" ] || usage
  need ssh python3
  umask 077
  mkdir -p "$dest"
  chmod 700 "$dest"
  dir=$(mktemp -d "$dest/.wallabag.XXXXXX")
  trap 'rm -rf -- "$dir"' EXIT
  log 'dumping wallabag database (read-only mariadb-dump --single-transaction)'
  # shellcheck disable=SC2016  # expands inside the container
  src_capture "$dir/wallabag.sql" docker exec wallabag-mariadb sh -c \
    'exec mariadb-dump -uroot -p"$MYSQL_ROOT_PASSWORD" --single-transaction --routines --databases wallabag' ||
    die 'could not read source SQL dump'
  tail -n 1 "$dir/wallabag.sql" | grep -q '^-- Dump completed' || die "dump looks truncated"
  counts dump_sql | sort >"$dir/counts-before.txt" || die 'could not read source counts'
  version=$(dump_sql 'select version()') && [ -n "$version" ] || die 'could not read source server version'
  printf '%s\n' "$version" >"$dir/server-version.txt"
  dump_images "$dir" || die 'could not read source images listing or matching archive'
  log "counts written:"
  cat "$dir/counts-before.txt"
  [ -f "$dir/images.tar" ] || rm -f "$dest/images.tar"
  mv -- "$dir"/* "$dest/"
)

RESTORE_DONE=0
restore_state() {
  [ "$RESTORE_DONE" = 1 ] && return 0
  RESTORE_DONE=1
  log "resuming Flux and scaling the app to $RESTORE_REPLICAS"
  flux_resume "$KS"
  kubectl scale deploy/wallabag -n "$NS" --replicas="$RESTORE_REPLICAS" >/dev/null
  kubectl rollout status deploy/wallabag -n "$NS" --timeout=300s >&2
}

cmd_restore() {
  local dir=${1:-}
  [ -f "$dir/wallabag.sql" ] || die "no $dir/wallabag.sql"
  need kubectl
  refuse_cutover_egress "$NS" restore
  RESTORE_REPLICAS=$(kubectl get deploy wallabag -n "$NS" -o jsonpath='{.spec.replicas}')
  RESTORE_REPLICAS=${RESTORE_REPLICAS:-1}
  [ "$RESTORE_REPLICAS" -gt 0 ] || RESTORE_REPLICAS=1
  trap restore_state EXIT
  log "suspending Flux Kustomization $KS and stopping the app"
  flux_suspend "$KS"
  kubectl scale deploy/wallabag -n "$NS" --replicas=0 >/dev/null
  kubectl wait --for=delete pod -l app.kubernetes.io/name=wallabag -n "$NS" --timeout=120s >/dev/null
  kubectl rollout status sts/wallabag-db -n "$NS" --timeout=180s >&2
  log "dropping and reloading database wallabag (grants are kept)"
  # shellcheck disable=SC2016  # expands inside the container
  kubectl exec -n "$NS" "$DB_POD" -- sh -c 'exec mariadb -uroot -p"$MYSQL_ROOT_PASSWORD" -e "drop database if exists wallabag"'
  # shellcheck disable=SC2016  # expands inside the container
  kubectl exec -i -n "$NS" "$DB_POD" -- sh -c 'exec mariadb -uroot -p"$MYSQL_ROOT_PASSWORD"' <"$dir/wallabag.sql"
  log "database restored"
  restore_state
  if [ -f "$dir/images.tar" ]; then
    log "restoring the images volume"
    kubectl exec -i -n "$NS" deploy/wallabag -- tar -C "$IMAGES_DIR" -xf - <"$dir/images.tar"
  fi
  log "restore finished"
}

verify_cleanup() {
  dst_sql "delete from wallabag_oauth2_access_tokens where client_id in (select id from wallabag_oauth2_clients where random_id='$CLIENT_ID'); delete from wallabag_oauth2_clients where random_id='$CLIENT_ID'" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}

app_info() { # app_info <src|dst>: the version string from /api/info on the container itself
  if [ "$1" = src ]; then
    src_run docker exec wallabag curl -fsS http://127.0.0.1/api/info
  else
    kubectl exec -n "$NS" deploy/wallabag -- curl -fsS http://127.0.0.1/api/info
  fi | jq -r .version
}

# A DNS or TLS timeout (or a broken exec) is not a blocked TCP connection.
probe_egress() {
  # shellcheck disable=SC2016 # the script expands in the pod
  timeout 20 kubectl exec -n "$NS" deploy/wallabag -- sh -c 'rc=0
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
  local dir=${1:-} t exp act maxid uid tok body sumt=0 n=0
  [ -f "$dir/counts-before.txt" ] || die "no $dir/counts-before.txt"
  need kubectl ssh jq openssl
  gw_setup "$HOSTNAME_FQDN"
  trap 'if [ "$VERIFY_REPORTED" = 0 ]; then echo "RESULT: verify aborted"; fi; verify_cleanup' EXIT

  echo "# versions"
  check mariadb-version "$(src_sql 'select version()')" "$(dst_sql 'select version()')"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    source_check_exited wallabag
    check wallabag-image "$(source_image wallabag)" "$(timeout 30 kubectl get deploy/wallabag -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')"
  else
    check wallabag-version "$(app_info src)" "$(app_info dst)"
  fi

  echo "# row counts: copy against the counts file written at dump time"
  while IFS='=' read -r t exp; do
    case $t in max_entry_id) act=$(dst_sql "select coalesce(max(id),0) from wallabag_entry") ;; *) act=$(dst_sql "select count(*) from $t") ;; esac
    check "count.$t" "$exp" "$act"
  done <"$dir/counts-before.txt"
  echo "# original's live counts, for context only"
  local live_counts
  live_counts=$(counts src_sql 2>/dev/null) || die 'could not read live source counts'
  printf '%s\n' "$live_counts" | tr '\n' ' '; echo

  echo "# content hashes (copy against the live original)"
  maxid=$(awk -F= '$1=="max_entry_id"{print $2}' "$dir/counts-before.txt")
  check "entries-hash(id<=$maxid)" "$(src_sql "$(entry_hash_sql "$maxid")")" "$(dst_sql "$(entry_hash_sql "$maxid")")"
  check users-hash "$(src_sql "$user_hash_sql")" "$(dst_sql "$user_hash_sql")"
  check tags-hash "$(src_sql "$tag_hash_sql")" "$(dst_sql "$tag_hash_sql")"
  check migrations-hash "$(src_sql "$migr_hash_sql")" "$(dst_sql "$migr_hash_sql")"

  echo "# through the Gateway (verified TLS, mode=$MODE)"
  body=$(gw_curl "https://$HOSTNAME_FQDN/api/info")
  check api-info-appname "wallabag" "$(jq -r .appname <<<"$body")"
  if [ "$SOURCE_STOPPED" = 1 ]; then
    check api-info-version "$(app_info dst)" "$(jq -r .version <<<"$body")"
  else
    check api-info-version "$(app_info src)" "$(jq -r .version <<<"$body")"
  fi
  body=$(gw_curl -L "https://$HOSTNAME_FQDN/login")
  check login-page-marker "yes" "$(grep -q '_username' <<<"$body" && echo yes || echo no)"

  echo "# authenticated API, copy only (temporary OAuth client and token, deleted afterwards)"
  dst_sql "delete from wallabag_oauth2_access_tokens where client_id in (select id from wallabag_oauth2_clients where random_id='$CLIENT_ID'); delete from wallabag_oauth2_clients where random_id='$CLIENT_ID'" >/dev/null
  dst_sql "insert into wallabag_oauth2_clients (random_id, redirect_uris, secret, allowed_grant_types, name, user_id) values ('$CLIENT_ID', 'a:0:{}', '$(openssl rand -hex 16)', 'a:0:{}', 'migrate-verify', NULL)" >/dev/null
  for uid in $(dst_sql "select id from wallabag_user order by id"); do
    n=$((n + 1))
    tok=$(openssl rand -hex 32)
    dst_sql "insert into wallabag_oauth2_access_tokens (client_id, user_id, token, expires_at, scope) select id, $uid, '$tok', unix_timestamp()+600, NULL from wallabag_oauth2_clients where random_id='$CLIENT_ID'" >/dev/null
    (umask 077; printf 'Authorization: Bearer %s\n' "$tok" >"$WORK/hdr")
    check "api.user$n.username-md5" "$(dst_sql "select md5(username) from wallabag_user where id=$uid")" \
      "$(gw_curl "https://$HOSTNAME_FQDN/api/user" | jq -r .username | tr -d '\n' | openssl md5 | awk '{print $NF}')"
    act=$(gw_curl "https://$HOSTNAME_FQDN/api/entries?perPage=1" | jq .total)
    check "api.user$n.entries-total" "$(dst_sql "select count(*) from wallabag_entry where user_id=$uid")" "$act"
    sumt=$((sumt + ${act:-0}))
    rm -f "$WORK/hdr"
  done
  check "api.entries-total-all-users" "$(dst_sql "select count(*) from wallabag_entry")" "$sumt"

  # Prove the in-pod probe works locally before interpreting a blocked connection.
  local local_probe address_probe=not-probed name_probe=not-probed
  local_probe=$(probe_egress http://127.0.0.1/api/info)
  check wallabag.net.local-probe open "$local_probe"
  if [ "$local_probe" = open ]; then
    address_probe=$(probe_egress https://1.1.1.1/)
    name_probe=$(probe_egress https://example.com/)
  fi
  check wallabag.net.public-address-is-blocked closed "$address_probe"
  check wallabag.net.public-name-is-blocked closed "$name_probe"

  VERIFY_REPORTED=1
  if [ "$FAILS" -gt 0 ]; then echo "RESULT: $FAILS check(s) FAILED"; exit 1; fi
  echo "RESULT: all checks passed"
}

case ${1:-} in
  dump) source_dump cmd_dump "${2:-}" exited:wallabag running:wallabag-mariadb ;;
  restore) shift; cmd_restore "$@" ;;
  verify) shift; cmd_verify "$@" ;;
  *) usage ;;
esac
