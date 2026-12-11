#!/usr/bin/env bash
# CouchDB migration: copy the data files from docker-host (read-only), restore
# them into the cluster KUBECONFIG points at, and verify the copy.
#
#   MIGRATE_SOURCE_HOST=user@host couchdb.sh dump <dir>
#   couchdb.sh restore <dir>
#   MIGRATE_SOURCE_HOST=user@host couchdb.sh verify <dir>
#
# Method: a tar of the volume's .couch files, read with `sudo tar` on the source
# (nothing is written there; replication is not used because it writes _local
# checkpoint documents on the source). The CouchDB backup guide says the .couch
# files may be copied at any time, that the append-only format keeps the copy
# usable, and that indexes (.shards) should be copied before the databases:
# https://docs.couchdb.org/en/stable/maintenance/backups.html
# Because that page does not promise a point-in-time snapshot of a database that
# is taking writes, dump reads the document list before and after the tar and
# retries until both agree, so the recorded state is exactly what the tar holds.
#
# Env: LONG_SECONDS (default 95, 0 skips) how long verify holds a _changes request
#      open through the Gateway; SAMPLE (default 25) documents compared per database.
# SOURCE_STOPPED=1: stop couchdb, do not remove it. Cold dump and verify
# run a network-disabled local reader on a throwaway copy of the archive.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
# shellcheck source-path=SCRIPTDIR
. "$HERE/lib.sh"

NS=couchdb
KS=couchdb
STS=couchdb
POD=couchdb-0
PVC=data-couchdb-0
HELPER=couchdb-restore
FQDN=couchdb.local.elmurphy.com
SRC_DATA=/var/lib/docker/volumes/couchdb-data/_data
ORIGINS="app://obsidian.md capacitor://localhost http://localhost https://disallowed.example"
LONG_SECONDS=${LONG_SECONDS:-95}
SAMPLE=${SAMPLE:-25}
TMPDB=migrate-verify-tmp

usage() { die "usage: $0 dump <dir> | restore <dir> | verify <dir>"; }

# shellcheck disable=SC2016  # the single quotes are intended: expand inside the container
# GET on the source, as the admin from the container's own environment (the
# password never reaches this terminal or the command line of this host).
src_api() { src_run docker exec couchdb sh -c 'exec curl -fsS -u "$COUCHDB_USER:$COUCHDB_PASSWORD" "http://127.0.0.1:5984$1"' _ "$1"; }
# shellcheck disable=SC2016
# The same on the copy: dst_api <path> for GET, dst_req <method> <path> otherwise.
dst_api() { kubectl exec -n "$NS" "$POD" -c couchdb -- sh -c 'exec curl -fsS -u "admin:$COUCHDB_PASSWORD" "http://127.0.0.1:5984$1"' _ "$1"; }
# shellcheck disable=SC2016
dst_req() { kubectl exec -n "$NS" "$POD" -c couchdb -- sh -c 'exec curl -fsS -X "$1" -u "admin:$COUCHDB_PASSWORD" "http://127.0.0.1:5984$2"' _ "$1" "$2"; }

# snapshot <api-fn> <outdir> [require-complete-docs]: record version, database
# list, info, winning revisions (_all_docs) and leaf revisions including
# conflicts/tombstones (_changes?style=all_docs). Require total_rows parity for
# dumps only; verify keeps its existing source and destination shape checks.
snapshot() {
  local api=$1 out=$2 complete=${3:-0} db
  rm -rf "$out" && mkdir -p "$out" || return 1
  "$api" / >"$out/root.json" &&
    jq -es 'length == 1 and (.[0].version | type == "string" and length > 0)' "$out/root.json" >/dev/null || return 1
  "$api" /_all_dbs | jq -jes '
    if length == 1 and (.[0] | type == "array" and all(.[]; type == "string" and length > 0))
    then .[0] | map(. + "\n") | join("") else error("invalid database list") end' | sort >"$out/dbs.txt" || return 1
  while IFS= read -r db; do
    "$api" "/$db" | jq -ers '
      if length == 1 and (.[0] | (.doc_count | type == "number") and (.doc_del_count | type == "number") and (.update_seq | type == "string"))
      then .[0] | "\(.doc_count) \(.doc_del_count) \(.update_seq | split("-")[0])" else error("invalid database metadata") end' >"$out/info-$db.txt" || return 1
    "$api" "/$db/_all_docs" | jq -jes --arg complete "$complete" '
      if length == 1 and (.[0].rows | type == "array") and
        ($complete == "0" or (.[0] | .total_rows == (.rows | length) and
          all(.rows[]; (.id | type == "string" and length > 0) and
                       (.value.rev | type == "string" and length > 0)) and
          ([.rows[].id] | unique | length) == .total_rows))
      then .[0].rows | map("\(.id)\t\(.value.rev)\n") | join("") else error("incomplete document listing") end' >"$out/docs-$db.tsv" || return 1
    "$api" "/$db/_changes?style=all_docs" | jq -jes '
      if length == 1 and (.[0].results | type == "array") then .[0].results | sort_by(.id) |
        map("\(.id)\t\([.changes[].rev] | sort | join(","))\(if .deleted then "\tdeleted" else "" end)\n") | join("")
      else error("invalid changes listing") end' >"$out/leaves-$db.tsv" || return 1
  done <"$out/dbs.txt"
}

h16() { shasum -a 256 | cut -c1-16; }

# summary <snapshot-dir>: key=value lines that can be compared across snapshots.
summary() {
  local out=$1 db dc dd us
  echo "version=$(jq -r .version <"$out/root.json")"
  echo "server=$(jq -S -c . <"$out/root.json" | h16)"
  echo "dbs=$(paste -sd, "$out/dbs.txt")"
  while IFS= read -r db; do
    read -r dc dd us <"$out/info-$db.txt"
    echo "$db.doc_count=$dc"
    echo "$db.doc_del_count=$dd"
    echo "$db.update_seq=$us"
    echo "$db.docs-sha256=$(h16 <"$out/docs-$db.tsv")"
    echo "$db.leaves-sha256=$(h16 <"$out/leaves-$db.tsv")"
    echo "$db.conflicted_docs=$(awk -F'\t' 'index($2, ",") > 0' "$out/leaves-$db.tsv" | wc -l | tr -d ' ')"
    echo "$db.tombstones=$(awk -F'\t' 'NF > 2' "$out/leaves-$db.tsv" | wc -l | tr -d ' ')"
  done <"$out/dbs.txt"
}

# The stopped database cannot serve its logical snapshot. Open only the
# archived copy in the same image, on an anonymous volume, with no network.
COLD_READER=
cold_reader_stop() {
  [ -z "$COLD_READER" ] || docker rm -fv "$COLD_READER" >/dev/null 2>&1 || true
}
# shellcheck disable=SC2016 # credentials are the local reader's, expanded there
cold_api() { docker exec "$COLD_READER" sh -c 'exec curl -fsS -u "$COUCHDB_USER:$COUCHDB_PASSWORD" "http://127.0.0.1:5984$1"' _ "$1"; }
cold_reader_start() {
  local archive=$1 image uuid n
  need docker openssl
  image=$(source_image couchdb)
  [ -n "$image" ] || die 'no source image for cold CouchDB reader'
  # The existing deployment carries the original's public server UUID. Keep
  # the same root identity comparison when the archive is opened offline.
  uuid=$(awk '$1 == "uuid" && $2 == "=" && $3 ~ /^[a-f0-9]+$/ {print $3}' "$HERE/../../kubernetes/apps/couchdb/app/app.yaml")
  [[ "$uuid" =~ ^[a-f0-9]{32}$ ]] || die 'missing declared CouchDB identity'
  COLD_READER=$(COUCHDB_PASSWORD=$(openssl rand -hex 20) docker run -d --network none \
    -e COUCHDB_USER=localreader -e COUCHDB_PASSWORD --entrypoint sh "$image" -c 'exec sleep 3600')
  docker exec -i "$COLD_READER" tar -C /opt/couchdb/data -xf - <"$archive" 2>/dev/null
  # shellcheck disable=SC2016 # the UUID is a parameter in the container shell
  docker exec "$COLD_READER" sh -c 'printf "[couchdb]\nuuid = %s\n" "$1" > /opt/couchdb/etc/local.d/10-migrate.ini' _ "$uuid"
  docker exec -d "$COLD_READER" docker-entrypoint.sh /opt/couchdb/bin/couchdb
  for n in $(seq 1 60); do
    if cold_api /_up 2>/dev/null | jq -e '.status == "ok"' >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  die 'offline CouchDB reader did not become ready'
}

# Enumerate the source separately from tar, preserving arbitrary path bytes.
# One manifest and one tar per consistency attempt, including in cold mode.
read_couch_archive() {
  local dir=$1
  # shellcheck disable=SC2016 # expanded on the source host
  SOURCE_STOPPED=1 src_capture "$dir/manifest" sudo -n sh -c '
    cd "$1" && find .shards shards _dbs.couch _nodes.couch -printf "%y\0%p\0%s\0" && printf ".complete\0"' _ "$SRC_DATA" &&
    SOURCE_STOPPED=1 src_capture "$dir/data.tar" sudo -n tar -C "$SRC_DATA" -cf - .shards shards _dbs.couch _nodes.couch &&
    tar_complete "$dir/data.tar" 2>/dev/null &&
    couch_archive_matches "$dir/data.tar" "$dir/manifest" || return 1
  rm -f "$dir/manifest"
}

couch_archive_matches() {
  python3 -I -c 'import os, sys, tarfile
with open(sys.argv[2], "rb") as f:
    fields = f.read().split(b"\0")
if fields[-2:] != [b".complete", b""] or (len(fields) - 2) % 3:
    sys.exit(1)
del fields[-2:]
source = {}
for kind, path, size in zip(fields[::3], fields[1::3], fields[2::3]):
    if kind not in (b"f", b"d") or path in source or not size.isdigit():
        sys.exit(1)
    source[path] = (kind, int(size) if kind == b"f" else 0)
roots = {b".shards": b"d", b"shards": b"d", b"_dbs.couch": b"f", b"_nodes.couch": b"f"}
if any(source.get(path, (None,))[0] != kind for path, kind in roots.items()):
    sys.exit(1)
archived = {}
with tarfile.open(sys.argv[1], "r:") as archive:
    for member in archive:
        path = os.fsencode(member.name)
        if path in archived or not (member.isfile() or member.isdir()):
            sys.exit(1)
        archived[path] = (b"d", 0) if member.isdir() else (b"f", member.size)
sys.exit(source != archived)' "$1" "$2" 2>/dev/null
}

cmd_dump() (
  local dest=${1:-} dir attempt
  [ -n "$dest" ] || usage
  need ssh jq shasum awk python3
  umask 077
  mkdir -p "$dest"
  chmod 700 "$dest"
  dir=$(mktemp -d "$dest/.couchdb.XXXXXX")
  trap 'cold_reader_stop; rm -rf -- "$dir"' EXIT
  if [ "$SOURCE_STOPPED" = 1 ]; then
    read_couch_archive "$dir" || die 'source archive is incomplete or differs from its file inventory'
    cold_reader_start "$dir/data.tar"
    snapshot cold_api "$dir/snapshot" 1 || die 'cannot read snapshot from archived CouchDB data'
    summary "$dir/snapshot" >"$dir/summary.txt"
    date -u +%Y-%m-%dT%H:%M:%SZ >"$dir/dumped-at.txt"
    shasum -a 256 "$dir/data.tar" | cut -c1-16 >"$dir/data.tar.sha256"
    echo 'attempts=1' >"$dir/record.txt"
    log 'cold CouchDB archive read in one attempt; snapshot recorded from offline reader'
    mv -- "$dir"/* "$dest/"
    exit 0
  fi
  for attempt in 1 2 3; do
    log "attempt $attempt: reading the source's document list (GET only)"
    if snapshot src_api "$dir/snapshot" 1; then
      log "reading the .couch files with sudo tar (indexes first, as the backup guide advises)"
      if ! read_couch_archive "$dir"; then
        log 'source archive is incomplete or differs from its file inventory; retrying'
        continue
      fi
    else
      log 'initial source snapshot failed; retrying'
      continue
    fi
    if snapshot src_api "$dir/after" 1 && [ "$(summary "$dir/snapshot")" = "$(summary "$dir/after")" ]; then
      summary "$dir/snapshot" >"$dir/summary.txt"
      date -u +%Y-%m-%dT%H:%M:%SZ >"$dir/dumped-at.txt"
      shasum -a 256 "$dir/data.tar" | cut -c1-16 >"$dir/data.tar.sha256"
      rm -rf "$dir/after"
      log "dump consistent; the source did not change while it was copied. Recorded state:"
      cat "$dir/summary.txt"
      rm -rf -- "$dest/snapshot"
      mv -- "$dir"/* "$dest/"
      exit 0
    fi
    log "final snapshot failed or the source changed during the copy; retrying"
  done
  die "could not read a consistent source archive; run dump again when the user's devices are quiet"
)

restore_state() {
  log "removing the helper pod, resuming Flux and scaling CouchDB to $RESTORE_REPLICAS"
  kubectl delete pod "$HELPER" -n "$NS" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  flux_resume "$KS"
  kubectl scale "sts/$STS" -n "$NS" --replicas="$RESTORE_REPLICAS" >/dev/null
  kubectl rollout status "sts/$STS" -n "$NS" --timeout=300s >&2
}

cmd_restore() {
  local dir=${1:-} image
  [ -f "$dir/data.tar" ] || die "no $dir/data.tar"
  need kubectl
  refuse_cutover_egress "$NS" restore
  RESTORE_REPLICAS=$(kubectl get "sts/$STS" -n "$NS" -o jsonpath='{.spec.replicas}')
  RESTORE_REPLICAS=${RESTORE_REPLICAS:-1}
  image=$(kubectl get "sts/$STS" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')
  trap restore_state EXIT
  log "suspending Flux Kustomization $KS and stopping CouchDB"
  flux_suspend "$KS"
  kubectl scale "sts/$STS" -n "$NS" --replicas=0 >/dev/null
  kubectl wait --for=delete "pod/$POD" -n "$NS" --timeout=120s >/dev/null
  kubectl delete pod "$HELPER" -n "$NS" --ignore-not-found --wait=true >/dev/null
  log "starting a helper pod on the data volume (same image, same user)"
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
    runAsUser: 5984
    runAsGroup: 5984
    fsGroup: 5984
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
          mountPath: /opt/couchdb/data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: $PVC
EOF
  kubectl wait --for=condition=Ready "pod/$HELPER" -n "$NS" --timeout=180s >/dev/null
  log "emptying the data volume, then unpacking the copy (replaces any earlier restore)"
  kubectl exec -n "$NS" "$HELPER" -- find /opt/couchdb/data -mindepth 1 -delete
  kubectl exec -i -n "$NS" "$HELPER" -- tar -C /opt/couchdb/data --no-same-owner -xf - <"$dir/data.tar"
  kubectl exec -n "$NS" "$HELPER" -- sh -c 'du -sk /opt/couchdb/data | cut -f1 | sed "s/^/unpacked KiB: /"; ls /opt/couchdb/data'
  log "restore finished; CouchDB starts when the trap scales it back up"
}

# cors_view: status line plus the CORS-relevant response headers, one per line.
cors_view() {
  tr -d '\r' | awk 'NR == 1 { print "status " $2 } NR > 1 { l = tolower($0); if (l ~ /^(access-control-[a-z-]+|vary):/) print l }' | sort
}

# cors_effect <preflight|simple> <origin>: what a browser acts on, read from a
# cors_view on stdin. CouchDB's own CORS layer cannot match Traefik byte for byte
# (204 vs 200, echoed request headers, expose-headers, no Vary), so the check is:
# the allowed origin is echoed (or absent), credentials are allowed when the origin is,
# and a preflight permits PUT and the Authorization and Content-Type headers.
cors_effect() {
  awk -v t="$1" '
    /^access-control-allow-origin:/ { o = $2 }
    /^access-control-allow-credentials:/ { c = $2 }
    /^access-control-allow-methods:/ { m = $0 }
    /^access-control-allow-headers:/ { h = $0 }
    END {
      print "origin=" (o == "" ? "none" : o)
      print "credentials=" (o == "" ? "n/a" : (c == "" ? "none" : c))
      if (t == "preflight") {
        print "put-allowed=" ((o != "" && m ~ /put/) ? "yes" : "no")
        print "headers-allowed=" ((o != "" && h ~ /authorization/ && h ~ /content-type/) ? "yes" : "no")
      }
    }' | paste -sd' ' -
}

verify_cleanup() {
  dst_req DELETE "/$TMPDB" >/dev/null 2>&1 || true
  cold_reader_stop
  rm -rf "$WORK"
}

# sample_ids <docs.tsv> <n>: n evenly spaced lines.
sample_lines() { awk -F'\t' -v n="$2" 'BEGIN{c=0} {rows[NR]=$0} END{ if(NR==0) exit; s=int(NR/n); if(s<1) s=1; for(i=1;i<=NR;i+=s) print rows[i] }' "$1"; }

# A DNS or TLS timeout (or a broken exec) is not a blocked TCP connection.
probe_egress() {
  # shellcheck disable=SC2016 # the script expands in the pod
  timeout 20 kubectl exec -n "$NS" "$POD" -c couchdb -- sh -c 'rc=0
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
  local dir=${1:-} k exp act db id rev enc ok n bad o src_h dst_h pw code t0 rc elapsed big bigref
  [ -f "$dir/summary.txt" ] || die "no $dir/summary.txt (run dump first)"
  need kubectl ssh jq shasum awk curl base64
  gw_setup "$FQDN"
  trap 'if [ "$VERIFY_REPORTED" = 0 ]; then echo "RESULT: verify aborted"; fi; verify_cleanup' EXIT
  snapshot dst_api "$WORK/copy" || die 'cannot read destination snapshot'
  summary "$WORK/copy" >"$WORK/copy-summary.txt"

  echo "# version, server identity, databases, counts and content hashes: copy against the record made at dump time ($(cat "$dir/dumped-at.txt"))"
  while IFS='=' read -r k exp; do
    act=$(awk -F= -v k="$k" '$1 == k { print substr($0, length(k) + 2) }' "$WORK/copy-summary.txt")
    check "$k" "$exp" "$act"
  done <"$dir/summary.txt"
  local sample_api=src_api
  if [ "$SOURCE_STOPPED" = 1 ]; then
    source_check_exited couchdb
    [ "$(shasum -a 256 <"$dir/data.tar" | cut -c1-16)" = "$(cat "$dir/data.tar.sha256")" ] || die 'CouchDB archive does not match its record'
    cold_reader_start "$dir/data.tar"
    sample_api=cold_api
  else
    check "version.live-source" "$(src_api / | jq -r .version)" "$(jq -r .version <"$WORK/copy/root.json")"
    echo "# the original's live values, for context only (the user's devices keep editing it)"
    src_api /obsidian | jq -r '"live source obsidian: doc_count=\(.doc_count) doc_del_count=\(.doc_del_count) update_seq=\(.update_seq | split("-")[0])"'
    snapshot src_api "$WORK/live" || die 'cannot read source snapshot'
    if [ "$(awk -F= '$1 ~ /docs-sha256$/' "$dir/summary.txt")" = "$(summary "$WORK/live" | awk -F= '$1 ~ /docs-sha256$/')" ]; then
      echo "live source document list is identical to the dump-time record"
    else
      echo "live source document list has changed since the dump (expected if the user edited notes)"
    fi
  fi

  echo "# sample of documents, full bodies at the recorded revision, hashed on both sides"
  while IFS= read -r db; do
    n=0 ok=0 bad=""
    while IFS=$'\t' read -r id rev; do
      n=$((n + 1))
      enc=$(jq -rn --arg i "$id" '$i | @uri')
      src_h=$("$sample_api" "/$db/$enc?rev=$rev" 2>/dev/null | jq -S -c . | h16 || true)
      dst_h=$(dst_api "/$db/$enc?rev=$rev" 2>/dev/null | jq -S -c . | h16 || true)
      if [ "$src_h" = "$dst_h" ]; then ok=$((ok + 1)); else bad="$bad $(printf %s "$id" | h16)"; fi
    done < <(sample_lines "$dir/snapshot/docs-$db.tsv" "$SAMPLE")
    check "sample.$db(bodies)" "$n" "$ok"
    [ -z "$bad" ] || echo "  mismatching id hashes:$bad"
  done <"$dir/snapshot/dbs.txt"

  echo "# through the Gateway (verified TLS, mode=$MODE)"
  check gw.up "ok" "$(gw_curl "https://$FQDN/_up" | jq -r .status)"
  check gw.unauthenticated-db-read "401" "$(gw_curl -o /dev/null -w '%{http_code}' "https://$FQDN/obsidian")"
  pw=$(kubectl get secret couchdb -n "$NS" -o jsonpath='{.data.COUCHDB_PASSWORD}' | base64 -d)
  (umask 077; printf 'Authorization: Basic %s\n' "$(printf 'admin:%s' "$pw" | base64 | tr -d '\n')" >"$WORK/hdr")
  pw=
  check gw.authenticated.doc_count "$(awk -F= '$1 == "obsidian.doc_count" { print $2 }' "$dir/summary.txt")" "$(gw_curl "https://$FQDN/obsidian" | jq -r .doc_count)"
  check gw.authenticated.first-id "$(head -1 "$dir/snapshot/docs-obsidian.tsv" | cut -f1 | tr -d '\n' | h16)" \
    "$(gw_curl "https://$FQDN/obsidian/_all_docs?limit=1" | jq -r '.rows[0].id' | tr -d '\n' | h16)"

  echo "# large request bodies through the Gateway (temporary database, removed afterwards)"
  dst_req PUT "/$TMPDB" >/dev/null 2>&1 || true
  big=$WORK/big.json
  bigref=$big
  [ "$MODE" = dev ] && bigref=/work/big.json
  head -c 6000000 /dev/zero | tr '\0' a | awk '{ printf "{\"_id\":\"six\",\"d\":\"%s\"}", $0 }' >"$big"
  code=$(gw_curl -o /dev/null -w '%{http_code}' -X PUT -H 'Content-Type: application/json' --data-binary "@$bigref" "https://$FQDN/$TMPDB/six")
  check body.single-doc-6MB "201" "$code"
  head -c 5000000 /dev/zero | tr '\0' a | awk '{ for (i = 1; i <= 3; i++) printf "%s{\"_id\":\"b%d\",\"d\":\"%s\"}", (i > 1 ? "," : "{\"docs\":["), i, $0; printf "]}" }' >"$big"
  code=$(gw_curl -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data-binary "@$bigref" "https://$FQDN/$TMPDB/_bulk_docs")
  check body.bulk-15MB "201" "$code"
  head -c 9000000 /dev/zero | tr '\0' a | awk '{ printf "{\"d\":\"%s\"}", $0 }' >"$big"
  code=$(gw_curl -o /dev/null -w '%{http_code}' -X PUT -H 'Content-Type: application/json' --data-binary "@$bigref" "https://$FQDN/$TMPDB/nine")
  check body.single-doc-9MB-rejected-by-couchdb "413" "$code"
  dst_req DELETE "/$TMPDB" >/dev/null
  rm -f "$big"

  if [ "$LONG_SECONDS" -gt 0 ]; then
    echo "# a _changes request held open for ${LONG_SECONDS}s through the Gateway (heartbeat every 10s)"
    # CouchDB restarts its idle timer on every heartbeat, so the stream is ended by
    # curl's --max-time (exit 28). Surviving until then means the Gateway did not cut it.
    t0=$(date +%s)
    rc=0
    GW_MAX_TIME=$((LONG_SECONDS + 5)) gw_curl -w '\n%{http_code}' \
      "https://$FQDN/obsidian/_changes?feed=continuous&since=now&heartbeat=10000" >"$WORK/long.out" || rc=$?
    elapsed=$(($(date +%s) - t0))
    n=$(grep -c '^$' "$WORK/long.out" || true)
    echo "held for ${elapsed}s, curl exit $rc, $n heartbeat lines received"
    check "long.status" "200" "$(grep -E '^[0-9]{3}$' "$WORK/long.out" | tail -1 || true)"
    check "long.alive-until-client-gave-up" "28" "$rc"
    check "long.held>=${LONG_SECONDS}s" "yes" "$([ "$elapsed" -ge "$LONG_SECONDS" ] && echo yes || echo no)"
    check "long.heartbeats>=$((LONG_SECONDS / 10 - 1))" "yes" "$([ "$n" -ge $((LONG_SECONDS / 10 - 1)) ] && echo yes || echo no)"
  fi
  rm -f "$WORK/hdr"

  echo "# CORS: the original (this laptop, public path through Traefik) against the copy (Gateway)"
  for o in $ORIGINS; do
    for t in preflight simple; do
      if [ "$t" = preflight ]; then
        set -- -i -X OPTIONS -H "Origin: $o" -H 'Access-Control-Request-Method: PUT' -H 'Access-Control-Request-Headers: authorization,content-type' "https://$FQDN/obsidian"
      else
        set -- -i -H "Origin: $o" "https://$FQDN/"
      fi
      if [ "$SOURCE_STOPPED" = 1 ]; then
        dst_h=$(gw_curl "$@" | cors_view)
        if [ "$o" = https://disallowed.example ]; then
          src_h='origin=none credentials=n/a'
          [ "$t" != preflight ] || src_h+=' put-allowed=no headers-allowed=no'
        else
          src_h="origin=$o credentials=true"
          [ "$t" != preflight ] || src_h+=' put-allowed=yes headers-allowed=yes'
        fi
        check "cors.${t}[$o]" "$src_h" "$(cors_effect "$t" "$o" <<<"$dst_h")"
      else
        src_h=$(curl -sS -m 20 "$@" | cors_view)
        dst_h=$(gw_curl "$@" | cors_view)
        check "cors.${t}[$o]" "$(cors_effect "$t" "$o" <<<"$src_h")" "$(cors_effect "$t" "$o" <<<"$dst_h")"
        if [ "$src_h" != "$dst_h" ]; then
          echo "  raw headers differ (informational):"
          echo "  original:"; printf '    %s\n' "${src_h//$'\n'/$'\n'    }"
          echo "  copy:"; printf '    %s\n' "${dst_h//$'\n'/$'\n'    }"
        fi
      fi
    done
  done

  # Prove the in-pod probe works locally before interpreting a blocked connection.
  local local_probe address_probe=not-probed name_probe=not-probed
  local_probe=$(probe_egress http://127.0.0.1:5984/_up)
  check couchdb.net.local-probe open "$local_probe"
  if [ "$local_probe" = open ]; then
    address_probe=$(probe_egress https://1.1.1.1/)
    name_probe=$(probe_egress https://example.com/)
  fi
  check couchdb.net.public-address-is-blocked closed "$address_probe"
  check couchdb.net.public-name-is-blocked closed "$name_probe"

  VERIFY_REPORTED=1
  if [ "$FAILS" -gt 0 ]; then echo "RESULT: $FAILS check(s) FAILED"; exit 1; fi
  echo "RESULT: all checks passed"
}

case ${1:-} in
  dump) source_dump cmd_dump "${2:-}" exited:couchdb ;;
  restore) shift; cmd_restore "$@" ;;
  verify) shift; cmd_verify "$@" ;;
  *) usage ;;
esac
