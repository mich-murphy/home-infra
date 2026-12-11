#!/usr/bin/env bash
# Recyclarr migration (Compose project `recyclarr`, Deployment `recyclarr` in namespace `arrs`).
# Dump from docker-host (read-only), restore into the cluster KUBECONFIG points at, and verify.
#
#   MIGRATE_SOURCE_HOST=user@host recyclarr.sh dump <dir>
#   recyclarr.sh restore <dir>
#   recyclarr.sh dev-keys                                  # DEV ONLY
#   MIGRATE_SOURCE_HOST=user@host recyclarr.sh verify <dir>
#
# What is carried (and why): state/ (which custom formats and quality profiles in Radarr and
# Sonarr Recyclarr created, and the server's job history; without it Recyclarr adopts them
# again by name) and resources/ (its Git clone of the TRaSH Guides; the copy has no internet
# to clone it again). Not carried: logs/ (the original's history; the verbose logs hold API
# response bodies), the lock file, and the empty files and directories left on the volume by
# earlier layouts. The configuration is not on the volume: both sides read docker/recyclarr
# from Git (the copy through a ConfigMap), and dump records the hashes the original reads.
#
# Dump method: state/server.db is SQLite in WAL mode, so state/ is read as one `sudo tar`
# stream with size, mtime and SHA-256 of its files compared before and after, retried until
# identical, then PRAGMA integrity_check on a laptop copy. resources/ is a second stream,
# accepted when the hashes of the tar's members equal a hash list taken on the source after it.
# Nothing is written on docker-host and nothing is stopped: `recyclarr sync --preview` on the
# original would write log files, so the original's last scheduled sync is read from its log.
#
# verify compares the copy with the dump and with the original: image, the configuration files
# both read, the keys (by hash), state/ and the guide clone on the volume, what the pod can
# reach, and a `sync --preview` against the Radarr and Sonarr copies whose result lines are
# compared with the original's last scheduled sync. VERIFY_SYNC=1 also runs a real sync on the
# copy (it can reach only the copies) when the preview shows no changes.
#
# The copy calls only the Radarr and Sonarr copies (bare names in the same namespace) and has
# no internet until cutover.
# SOURCE_STOPPED=1: stop recyclarr, without removing it, for dump and verify.
set -euo pipefail
umask 077

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
# shellcheck source-path=SCRIPTDIR
. "$HERE/lib.sh"

NS=arrs
KS=recyclarr
APP=recyclarr
SRC_DIR=/var/lib/docker/volumes/recyclarr-data/_data
# Where the original reads its configuration (the Git checkout Portainer unpacks).
SRC_CONFIG_DIR=/srv/portainer/portainer-compose-unpacker/stacks/recyclarr/home-infra/docker/recyclarr
CONFIG_FILES="recyclarr.yml settings.yml custom-formats/radarr/dual-audio-original-english.json custom-formats/radarr/dual-audio-release-title.json custom-formats/sonarr/dual-audio-original-english.json custom-formats/sonarr/dual-audio-release-title.json"
RUN_UID=1000

usage() { die "usage: $0 dump <dir> | restore <dir> | dev-keys | verify <dir>"; }
kv() { awk -F= -v k="$1" '$1 == k { print substr($0, length(k) + 2) }' "$2"; }
now() { date +%s; }
sha() { shasum -a 256 | cut -c1-64; }
h16() { shasum -a 256 | cut -c1-16; }
# src_get <words>: src_run, retried once (SSH to docker-host times out now and then).
src_get() { src_run "$@" || { sleep 3; src_run "$@"; }; }

# ---------------------------------------------------------------- dump
# src_state: size, mtime and SHA-256 of every file under state/ but the lock. Reads only.
src_state() {
  # shellcheck disable=SC2016  # expanded by the remote shell
  SOURCE_STOPPED=1 src_framed sudo -n bash -o pipefail -c 'cd "$1" && find state -type f ! -name "*.lock" | LC_ALL=C sort | while IFS= read -r f; do
    size=$(stat -c %s "$f") && mtime=$(stat -c %Y "$f") && sum=$(sha256sum <"$f") || exit 1
    printf "%s %s %s %s\n" "$f" "$size" "$mtime" "${sum%% *}" || exit 1
  done && printf "%s\n" .complete' _ "$SRC_DIR"
}
src_statetar() { src_run sudo -n tar -C "$SRC_DIR" --exclude='*.lock' -cf - state; }
src_restar() { src_run sudo -n tar -C "$SRC_DIR" -cf - resources 2>/dev/null; }
src_reshashes() {
  # shellcheck disable=SC2016
  SOURCE_STOPPED=1 src_framed sudo -n sh -c 'cd "$1" && find resources -type f -exec sha256sum {} + && printf "%s\n" .complete' _ "$SRC_DIR" | LC_ALL=C sort
}
# tar_hashes <tar> <required root>: "sha256  path" of every regular file in a tar, without extracting it
# (the macOS filesystem is case-insensitive).
TAR_HASH_PY=$(cat <<'PY'
import hashlib, sys, tarfile
with tarfile.open(sys.argv[1]) as t:
    root_found = False
    for m in t:
        if m.isdir() and m.name == sys.argv[2]:
            root_found = True
        if m.isfile():
            h = hashlib.sha256()
            f = t.extractfile(m)
            for b in iter(lambda: f.read(1 << 20), b""):
                h.update(b)
            print(h.hexdigest() + "  " + m.name)
    if not root_found:
        sys.exit(1)
PY
)
tar_hashes() { python3 -I -c "$TAR_HASH_PY" "$@" | LC_ALL=C sort; }

tables() { sqlite3 "$1" "select name from sqlite_master where type='table' and name not like 'sqlite_%' order by 1"; }

# analyze <state tar> <out>: extract a throwaway copy on this machine, run integrity_check on
# state/server.db and write integrity=, count.<table>= and sha.<table>= (a hash of the sorted
# rendered rows), plus file.<path>= for the other state files. A subshell, so that its own exit
# trap removes the throwaway copy on failure too. The same sqlite3 build renders the dump and
# the copy inside one verify run.
analyze() (
  local tar=$1 out=$2 t d db f
  d=$(mktemp -d)
  trap 'rm -rf "$d"' EXIT
  chmod 700 "$d"
  tar -C "$d" -xf "$tar"
  db=$d/state/server.db
  [ -f "$db-wal" ] || : >"$db-wal"
  {
    echo "integrity=$(sqlite3 "$db" 'PRAGMA integrity_check;' | tr '\n' ' ' | sed 's/ $//')"
    for t in $(tables "$db"); do
      echo "count.$t=$(sqlite3 "$db" "select count(*) from \"$t\"")"
      echo "sha.$t=$(sqlite3 "$db" "select * from \"$t\"" | LC_ALL=C sort | h16)"
    done
    (cd "$d" && find state -type f ! -name 'server.db*' | LC_ALL=C sort) | while read -r f; do
      echo "file.$f=$(sha <"$d/$f")"
    done
  } >"$out"
  chmod 600 "$out"
)

cmd_dump() (
  local dir=${1:-} t0 before after n ok attempts=0 day hashes expected health image
  local counts_pattern=$'^logs files=[0-9]+ mib=[0-9]+\nother top-level entries=[0-9]+$'
  [ -n "$dir" ] || usage
  need ssh sqlite3 shasum tar python3
  t0=$(now)
  mkdir -p "$dir"
  chmod 700 "$dir"
  trap 'rm -f "$dir"/*.part' EXIT
  rm -f -- "$dir/record.txt"
  if [ "$SOURCE_STOPPED" = 0 ]; then
    # shellcheck disable=SC2016
    health=$(src_framed sh -c 'docker exec "$1" wget -q -O - "$2" && printf "\n%s\n" .complete' _ "$APP" http://127.0.0.1:7983/livez | tr -d ' \n') || die 'cannot read original health'
    [ "$health" = Healthy ] || die "the original does not answer /livez"
  fi
  log "state/ (read-only sudo tar, state compared before and after)"
  ok=0
  for n in 1 2 3 4 5 6 7 8; do
    attempts=$n
    if before=$(src_state) && [[ $before == 'state/server.db '* || $before == *$'\nstate/server.db '* ]] &&
      src_statetar >"$dir/state.tar.part" 2>/dev/null && tar_complete "$dir/state.tar.part" 2>/dev/null &&
      after=$(src_state) && [ "$before" = "$after" ] &&
      hashes=$(tar_hashes "$dir/state.tar.part" state 2>/dev/null) &&
      expected=$(awk '{ h=$NF; sub(/ [^ ]+ [^ ]+ [^ ]+$/, ""); print h "  " $0 }' <<<"$before" | LC_ALL=C sort) &&
      [ "$hashes" = "$expected" ]; then
      ok=1
      break
    fi
    [ "$SOURCE_STOPPED" = 0 ] || break
    log "state read failed or a file changed (attempt $n); retrying"
    sleep 2
  done
  [ "$ok" = 1 ] || die "no consistent copy of state/ after $attempts attempts; run dump again"
  mv "$dir/state.tar.part" "$dir/state.tar"
  printf '%s\n' "$before" | awk '{ print $1 " size=" $2 " mtime=" $3 " sha256=" $4 }' >"$dir/source-files.txt"
  analyze "$dir/state.tar" "$dir/summary.txt"
  grep -qx 'integrity=ok' "$dir/summary.txt" || die "integrity_check on the copy of server.db did not say ok"
  log "resources/ (read-only sudo tar, member hashes compared with a hash list taken after it)"
  ok=0
  for n in 1 2 3 4; do
    if src_restar >"$dir/resources.tar.part" && tar_complete "$dir/resources.tar.part" 2>/dev/null &&
      tar_hashes "$dir/resources.tar.part" resources >"$dir/resources.sha.part" 2>/dev/null &&
      hashes=$(src_reshashes) &&
      [ "$(<"$dir/resources.sha.part")" = "$hashes" ]; then
      ok=1
      break
    fi
    [ "$SOURCE_STOPPED" = 0 ] || break
    log "resources read failed or a file changed (attempt $n); retrying"
  done
  [ "$ok" = 1 ] || die "resources/ kept changing; run dump again"
  mv "$dir/resources.tar.part" "$dir/resources.tar"
  mv "$dir/resources.sha.part" "$dir/resources.sha"
  # The configuration the original reads, as hashes.
  # shellcheck disable=SC2016,SC2086  # expanded by the remote shell; CONFIG_FILES is a word list
  src_framed sudo -n sh -c 'cd "$1" && shift && sha256sum "$@" && printf "%s\n" .complete' _ "$SRC_CONFIG_DIR" $CONFIG_FILES |
    LC_ALL=C sort -k2 >"$dir/config.sha.part" || die 'cannot read original config hashes'
  # shellcheck disable=SC2086  # a fixed word list of required paths
  expected=$(printf '%s\n' $CONFIG_FILES | LC_ALL=C sort)
  [ "$(awk '$1 ~ /^[0-9a-f]+$/ && length($1) == 64 { print $2 }' "$dir/config.sha.part" | LC_ALL=C sort)" = "$expected" ] || die 'incomplete config hashes'
  mv "$dir/config.sha.part" "$dir/config.sha"
  # The original's last scheduled sync, from its server log: the per-instance result lines
  # without their time stamps and job id (counts and fixed texts, no item names).
  # shellcheck disable=SC2016
  src_framed sudo -n bash -o pipefail -c 'f=$(ls -t "$1"/logs/server/*.debug.log | sed -n "1p") || exit 1
    d=$({ grep -E "INF\] Scheduled sync at " "$f" || [ "$?" = 1 ]; } | tail -1 | cut -c2-11) || exit 1
    printf "day=%s\n" "$d" || exit 1
    { grep -E "^\[$d [0-9:]+ INF\] ((radarr|sonarr): |Sync (job|instance) )" "$f" || [ "$?" = 1 ]; } | tail -40 &&
      printf "%s\n" .complete' _ "$SRC_DIR" |
    sed -E 's/^\[[0-9-]+ [0-9:]+ INF\] //; s/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/<job>/g; s/ at [0-9/]+ [0-9:]+( [+-][0-9:]+)?//' >"$dir/last-sync.txt.part" || die 'cannot read original sync summary'
  grep -Eq '^day=([0-9]{4}-[0-9]{2}-[0-9]{2})?$' "$dir/last-sync.txt.part" || die 'incomplete last scheduled sync read'
  mv "$dir/last-sync.txt.part" "$dir/last-sync.txt"
  day=$(sed -n 's/^day=//p' "$dir/last-sync.txt")
  # What stays behind on docker-host, as counts.
  # shellcheck disable=SC2016
  src_framed sudo -n bash -o pipefail -c 'cd "$1" || exit; files=$(find logs -type f | wc -l) && mib=$(du -sm logs | cut -f1) &&
    count=$(ls -A | awk '\''!/^(state|resources|logs)$/ { n++ } END { print n+0 }'\'') &&
    printf "logs files=%s mib=%s\nother top-level entries=%s\n%s\n" "$files" "$mib" "$count" .complete' _ "$SRC_DIR" >"$dir/not-carried.txt.part" || die 'cannot read excluded-file counts'
  [[ $(<"$dir/not-carried.txt.part") =~ $counts_pattern ]] || die 'incomplete excluded-file counts'
  mv "$dir/not-carried.txt.part" "$dir/not-carried.txt"
  # shellcheck disable=SC2016
  image=$(src_framed sh -c 'docker inspect "$1" --format "$2" && printf "%s\n" .complete' _ "$APP" '{{.Config.Image}}') || die 'cannot inspect Recyclarr image'
  [[ $image =~ ^[^[:space:]]+$ ]] || die 'invalid Recyclarr image inspection'
  {
    echo "dumped_at=$(date -u +%FT%TZ)"
    echo "image=$image"
    echo "attempts=$attempts"
    echo "state.tar.sha256=$(sha <"$dir/state.tar")"
    echo "resources.tar.sha256=$(sha <"$dir/resources.tar")"
    echo "resources.sha.sha256=$(sha <"$dir/resources.sha")"
    echo "resources.count=$(wc -l <"$dir/resources.sha" | tr -d ' ')"
    echo "config.sha.sha256=$(sha <"$dir/config.sha")"
    echo "last_scheduled_sync_day=$day"
    echo "tables=$(grep -c '^count\.' "$dir/summary.txt")"
  } >"$dir/record.txt"
  chmod 600 "$dir"/*
  log "dumped in $(($(now) - t0)) s ($attempts state attempt(s)); $(grep -E '^(image|resources.count|tables|last_scheduled_sync_day)=' "$dir/record.txt" | sed -E 's/@sha256:([0-9a-f]{12})[0-9a-f]*/@\1/' | tr '\n' ' ')"
)

# ---------------------------------------------------------------- restore
PREP=
STOPPED=0
restore_state() {
  trap - EXIT
  set +e
  [ -z "$PREP" ] || rm -rf "$PREP"
  kubectl delete pod "$APP-restore" -n "$NS" --ignore-not-found --wait=true >/dev/null 2>&1
  if [ "$STOPPED" = 1 ]; then
    log "resuming Flux and starting $APP"
    flux_resume "$KS"
    kubectl scale "deploy/$APP" -n "$NS" --replicas=1 >/dev/null
    timeout 630 kubectl rollout status "deploy/$APP" -n "$NS" --timeout=600s >&2
  fi
}

cmd_restore() {
  local dir=${1:-} f image want t0
  [ -n "$dir" ] || usage
  for f in state.tar resources.tar resources.sha record.txt summary.txt; do
    [ -f "$dir/$f" ] || die "no complete dump in $dir ($f is missing; run dump first)"
  done
  need kubectl sqlite3 tar shasum
  refuse_cutover_egress "$NS" restore
  FAILS=0
  t0=$(now)
  check dump.state.tar-sha256 "$(kv state.tar.sha256 "$dir/record.txt")" "$(sha <"$dir/state.tar")"
  check dump.resources.tar-sha256 "$(kv resources.tar.sha256 "$dir/record.txt")" "$(sha <"$dir/resources.tar")"
  [ "$FAILS" = 0 ] || die "a dump file does not match its record"
  PREP=$(mktemp -d)
  chmod 700 "$PREP"
  trap restore_state EXIT
  # Ship one self-contained database file: fold the -wal into it on this machine (on the
  # extracted copy only), so no -wal or stale -shm is carried.
  tar -C "$PREP" -xf "$dir/state.tar"
  [ -f "$PREP/state/server.db-wal" ] || : >"$PREP/state/server.db-wal"
  sqlite3 "$PREP/state/server.db" 'PRAGMA wal_checkpoint(TRUNCATE);' >/dev/null
  [ "$(sqlite3 "$PREP/state/server.db" 'PRAGMA integrity_check;')" = ok ] || die "integrity_check failed after the checkpoint"
  rm -f "$PREP/state/server.db-shm" "$PREP/state/server.db-wal"
  COPYFILE_DISABLE=1 tar -C "$PREP" -cf "$PREP/state.tar" state
  want=$({ cat "$dir/resources.sha"; (cd "$PREP" && find state -type f -exec shasum -a 256 {} +); } | LC_ALL=C sort | sha)
  rm -rf "${PREP:?}/state"
  log "suspending Flux Kustomization $KS and stopping $APP"
  flux_suspend "$KS"
  STOPPED=1
  image=$(kubectl get "deploy/$APP" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')
  kubectl scale "deploy/$APP" -n "$NS" --replicas=0 >/dev/null
  timeout 200 kubectl wait --for=delete pod -l "app.kubernetes.io/name=$APP" -n "$NS" --timeout=180s >/dev/null
  kubectl delete pod "$APP-restore" -n "$NS" --ignore-not-found --wait=true >/dev/null
  kubectl apply -n "$NS" -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $APP-restore
  labels:
    app.kubernetes.io/name: $APP-restore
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
        - name: data
          mountPath: /config
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: $APP-data
EOF
  timeout 200 kubectl wait --for=condition=Ready "pod/$APP-restore" -n "$NS" --timeout=180s >/dev/null
  kubectl exec -n "$NS" "$APP-restore" -- find /config -mindepth 1 -delete
  kubectl exec -i -n "$NS" "$APP-restore" -- tar -C /config -o -xf - <"$PREP/state.tar"
  kubectl exec -i -n "$NS" "$APP-restore" -- tar -C /config -o -xf - <"$dir/resources.tar"
  check "restore.volume-hash-list($(($(wc -l <"$dir/resources.sha") + $(grep -c '^file\.' "$dir/summary.txt") + 1)) files)" "$want" \
    "$(kubectl exec -n "$NS" "$APP-restore" -- sh -c 'cd /config && find state resources -type f -exec sha256sum {} +' | LC_ALL=C sort | sha)"
  kubectl delete pod "$APP-restore" -n "$NS" --wait=true >/dev/null
  if [ "$FAILS" -gt 0 ]; then die "restore: $FAILS check(s) FAILED"; fi
  log "restored in $(($(now) - t0)) s; $APP starts when the trap scales it back up"
}

# ---------------------------------------------------------------- dev-keys (dev only)
# Recyclarr must present Radarr's and Sonarr's own API keys. On prod they come from 1Password;
# on dev this copies them from the restored copies' config.xml into the optional Secret
# flux-system/dev-secret-overrides (kubernetes/README.md), which feeds the fake secret store.
# The keys are never printed and never in Git or the OCI artifact.
pod_key() { kubectl exec -n "$NS" "deploy/$1" -- sed -n 's:.*<ApiKey>\(.*\)</ApiKey>.*:\1:p' /config/config.xml | tr -d '\r\n'; }

cmd_dev_keys() {
  local r s n want
  need kubectl shasum
  kubectl get secret dev-ca -n cert-manager >/dev/null 2>&1 || die "refusing to run: this is not the dev cluster (no dev-ca secret)"
  r=$(pod_key radarr)
  s=$(pod_key sonarr)
  [[ $r =~ ^[0-9a-f]{32}$ ]] && [[ $s =~ ^[0-9a-f]{32}$ ]] || die "a key read from the copies is not 32 hex characters"
  if kubectl get secret dev-secret-overrides -n flux-system >/dev/null 2>&1; then
    printf '{"stringData":{"RADARR_API_KEY":"%s","SONARR_API_KEY":"%s"}}' "$r" "$s" |
      kubectl patch secret dev-secret-overrides -n flux-system --type merge --patch-file /dev/stdin >/dev/null
  else
    printf '{"apiVersion":"v1","kind":"Secret","metadata":{"name":"dev-secret-overrides","namespace":"flux-system"},"stringData":{"RADARR_API_KEY":"%s","SONARR_API_KEY":"%s"}}' "$r" "$s" |
      kubectl create -f - >/dev/null
  fi
  want=$(printf '%s' "$r" | h16)
  kubectl annotate kustomization infra-configs -n flux-system "reconcile.fluxcd.io/requestedAt=$(date +%s)" --overwrite >/dev/null
  for n in $(seq 1 48); do
    kubectl annotate externalsecret "$APP" -n "$NS" "force-sync=$(date +%s)" --overwrite >/dev/null 2>&1 || true
    sleep 5
    [ "$(kubectl get secret "$APP" -n "$NS" -o jsonpath='{.data.RADARR_API_KEY}' 2>/dev/null | base64 -d | h16)" = "$want" ] && break
  done
  [ "$(kubectl get secret "$APP" -n "$NS" -o jsonpath='{.data.RADARR_API_KEY}' | base64 -d | h16)" = "$want" ] || die "the Secret $NS/$APP never took the new keys"
  kubectl delete pod -l "app.kubernetes.io/name=$APP" -n "$NS" --wait=true >/dev/null
  timeout 630 kubectl rollout status "deploy/$APP" -n "$NS" --timeout=600s >&2
  log "dev keys in place after $((n * 5)) s; $APP restarted"
}

# ---------------------------------------------------------------- verify
# Files under resources/ that Recyclarr rewrites on every attempt to update the guide: the
# provider's state file, and FETCH_HEAD and index of the Git clone. Before cutover the copy has
# no internet, so once the last successful update is about an hour old it retries every few
# minutes and each attempt fails after about 4.5 minutes (measured on dev). These files are
# reported as INFO; every other file must equal the dump. A sync waits for a running attempt,
# so the preview below can take that long.
GUIDE_VOLATILE='  resources/[^/]+/git/([^/]+\.state\.json|[^/]+/\.git/(FETCH_HEAD|index))$'

verify_cleanup() {
  trap - EXIT
  set +e
  [ -z "$WORK" ] || rm -rf "$WORK"
}

pod_x() { kubectl exec -n "$NS" "deploy/$APP" -- "$@"; }
pod_log() { kubectl logs -n "$NS" "deploy/$APP" --tail=-1 2>/dev/null || true; }
# pod_nc <host> <port>: open or closed, from the Recyclarr pod's own nc.
pod_nc() {
  # shellcheck disable=SC2016  # expanded in the pod
  pod_x sh -c 'nc -z -w 4 "$1" "$2" >/dev/null 2>&1 && echo open || echo closed' _ "$1" "$2" 2>/dev/null || true
}
# job_lines <n>: the per-instance result lines the server logged after its first n log lines,
# without time stamps (fixed texts and counts; no item names).
job_lines() {
  pod_log | tail -n "+$(($1 + 1))" | jq -R -r 'fromjson? | (.message // "") | select(test("^(radarr|sonarr): "))' |
    sed -E 's/ at [0-9/]+ [0-9:]+( [+-][0-9:]+)?//'
}
# arr_hash <app> <port>: a hash of what Recyclarr manages in a Radarr or Sonarr copy, read from
# its API inside its own pod with its own key (the key never leaves the pod).
arr_hash() {
  # shellcheck disable=SC2016  # expanded in the pod
  kubectl exec -n "$NS" "deploy/$1" -- sh -c 'for p in customformat qualityprofile qualitydefinition config/mediamanagement config/naming; do sed -n "s#.*<ApiKey>\(.*\)</ApiKey>.*#X-Api-Key: \1#p" /config/config.xml | tr -d "\r" | curl -fsS -m 30 -H @- "http://127.0.0.1:$1/api/v3/$p" || echo "FAILED $p"; done | sha256sum | cut -c1-16' _ "$2" 2>/dev/null || true
}
# state_rows <state tar> <table>: one line per row (JSON, rendered by this machine's sqlite3),
# sorted. A subshell with its own exit trap, as in analyze.
state_rows() (
  local d
  d=$(mktemp -d)
  trap 'rm -rf "$d"' EXIT
  chmod 700 "$d"
  tar -C "$d" -xf "$1"
  [ -f "$d/state/server.db-wal" ] || : >"$d/state/server.db-wal"
  sqlite3 -json "$d/state/server.db" "select * from \"$2\"" | sed -e 's/^\[//' -e 's/\]$//' -e 's/,$//' | LC_ALL=C sort
)
pod_statefiles() {
  # shellcheck disable=SC2016
  pod_x sh -c 'cd /config && find state -type f ! -name "*.lock" -exec stat -c "%n %s %Y" {} + | sort' 2>/dev/null || true
}
# fetch_copy_state <tar>: the copy's state/ from the running pod, accepted when the size and
# mtime of its files are the same before and after the stream.
fetch_copy_state() {
  local out=$1 before after n
  for n in 1 2 3 4 5 6; do
    COPY_TRIES=$n
    before=$(pod_statefiles)
    pod_x tar -C /config --exclude='*.lock' -cf - state >"$out" 2>/dev/null
    after=$(pod_statefiles)
    [ -n "$before" ] && [ "$before" = "$after" ] && return 0
    sleep 3
  done
  return 1
}

cmd_verify() {
  local dir=${1:-} f t0 got want n0 gwip oip podip t rh0 sh0 added
  [ -n "$dir" ] || usage
  for f in state.tar resources.tar resources.sha config.sha last-sync.txt record.txt summary.txt; do
    [ -f "$dir/$f" ] || die "no complete dump in $dir ($f is missing; run dump first)"
  done
  need kubectl ssh jq shasum sqlite3 tar awk
  FAILS=0
  if [ "$SOURCE_STOPPED" = 1 ]; then source_check_exited "$APP"; fi
  t0=$(now)
  WORK=$(mktemp -d)
  chmod 700 "$WORK"
  trap verify_cleanup EXIT

  echo "flux Kustomization $KS spec.suspend=$(kubectl get ks "$KS" -n flux-system -o jsonpath='{.spec.suspend}')"
  echo "# the dump against its record"
  check dump.state.tar-sha256 "$(kv state.tar.sha256 "$dir/record.txt")" "$(sha <"$dir/state.tar")"
  check dump.resources.tar-sha256 "$(kv resources.tar.sha256 "$dir/record.txt")" "$(sha <"$dir/resources.tar")"
  check dump.resources.sha-sha256 "$(kv resources.sha.sha256 "$dir/record.txt")" "$(sha <"$dir/resources.sha")"
  check dump.config.sha-sha256 "$(kv config.sha.sha256 "$dir/record.txt")" "$(sha <"$dir/config.sha")"

  echo "# the workload"
  check namespace.pod-security-enforce restricted "$(kubectl get ns "$NS" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')"
  got=$(kubectl get "deploy/$APP" -n "$NS" -o jsonpath='{.status.readyReplicas}')
  check ready-replicas 1 "$got"
  if [ "$got" != 1 ]; then
    echo "INFO $APP is not running: the other checks are skipped"
    echo "RESULT: $FAILS check(s) FAILED"
    exit 1
  fi
  for f in radarr sonarr; do
    check "$f-copy.ready-replicas" 1 "$(kubectl get "deploy/$f" -n "$NS" -o jsonpath='{.status.readyReplicas}')"
  done
  echo "INFO before cutover: cutover egress policies for $APP applied in $NS: $(kubectl get ciliumnetworkpolicy -n "$NS" -o name | grep -c "$APP-egress-internet" || true)"
  check persistence.data-is-on-its-claim yes "$(on_claim "$NS" "deploy/$APP" /config "$APP-data")"
  # shellcheck disable=SC2016  # expanded in the pod
  check process.uid-and-read-only-root "1000 read-only" "$(pod_x sh -c 'printf "%s " "$(awk "/^Uid/ {print \$2}" /proc/1/status)"; if touch /x 2>/dev/null; then echo writable; else echo read-only; fi' 2>/dev/null || true)"

  echo "# image and the original (docker inspect, its healthcheck request, and the files it reads)"
  want=$(kv image "$dir/record.txt")
  check image.copy-equals-original-at-dump "$want" "$(kubectl get "deploy/$APP" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')"
  check image.original-now-equals-dump "$want" "$(src_get docker inspect "$APP" --format '{{.Config.Image}}')"
  if [ "$SOURCE_STOPPED" = 0 ]; then
    check original-livez Healthy "$(src_get docker exec "$APP" wget -q -O - http://127.0.0.1:7983/livez | tr -d ' \n')"
  fi
  # shellcheck disable=SC2016,SC2086  # expanded by the remote shell; CONFIG_FILES is a word list
  check config.original-now-equals-dump "$(sha <"$dir/config.sha")" "$(src_get sudo -n sh -c 'cd "$1" && shift && sha256sum "$@"' _ "$SRC_CONFIG_DIR" $CONFIG_FILES | LC_ALL=C sort -k2 | sha)"
  # shellcheck disable=SC2016,SC2086
  check "config.copy-reads-the-same-files($(wc -l <"$dir/config.sha" | tr -d ' ') files)" "$(sha <"$dir/config.sha")" "$(pod_x sh -c 'cd /etc/recyclarr && sha256sum "$@"' _ $CONFIG_FILES | LC_ALL=C sort -k2 | sha)"
  # shellcheck disable=SC2016  # expanded in the pod
  check config.directories "/etc/recyclarr /config /config/state" "$(pod_x sh -c 'echo "$RECYCLARR_CONFIG_DIR $RECYCLARR_DATA_DIR $RECYCLARR_STATE_DIR"')"
  # shellcheck disable=SC2016
  check schedule.as-in-settings-and-compose-timezone "Sync schedule $(pod_x sed -n 's/^ *cron: *"\(.*\)"/\1/p' /etc/recyclarr/settings.yml) ($(pod_x sh -c 'echo "$TZ"'))" \
    "$(pod_log | jq -R -r 'fromjson? | select((.message_template // "") | startswith("Sync schedule")) | .message' | tail -1 | sed 's/; next.*//')"

  echo "# the server"
  check server.livez-readyz "Healthy Healthy" "$(pod_x wget -q -O - http://127.0.0.1:7983/livez 2>/dev/null || true) $(pod_x wget -q -O - http://127.0.0.1:7983/readyz 2>/dev/null || true)"
  # shellcheck disable=SC2016
  check server.api-without-a-key 401 "$(pod_x sh -c 'wget -q -S -O /dev/null http://127.0.0.1:7982/api/v1/sync/schedule 2>&1 | grep -oE "HTTP/[0-9.]+ [0-9]+" | tail -1 | cut -d" " -f2' 2>/dev/null || true)"

  echo "# keys (compared by hash, never printed)"
  for f in radarr sonarr; do
    t=$(tr '[:lower:]' '[:upper:]' <<<"$f")_API_KEY
    if [ "$(kubectl get secret "$APP" -n "$NS" -o jsonpath="{.data.$t}" | base64 -d | h16)" = "$(pod_key "$f" | h16)" ]; then got=yes; else got=no; fi
    check "keys.$f-key-equals-the-copy's-config.xml" yes "$got"
  done
  if [ "$(kubectl get secret "$APP" -n "$NS" -o jsonpath='{.data.RECYCLARR_API_KEY}' | base64 -d | wc -c)" -ge 32 ]; then got=yes; else got=no; fi
  check keys.server-key-is-32-characters-or-more yes "$got"

  echo "# what the pod can reach (its own nc)"
  check net.to-radarr-and-sonarr "open open" "$(pod_nc radarr 7878) $(pod_nc sonarr 8989)"
  check net.to-lidarr-and-prowlarr-is-blocked "closed closed" "$(pod_nc lidarr 8686) $(pod_nc prowlarr 9696)"
  check net.to-the-internet-is-blocked "closed closed" "$(pod_nc 1.1.1.1 443) $(pod_nc github.com 443)"
  check net.to-the-api-server-is-blocked closed "$(pod_nc kubernetes.default.svc 443)"
  gwip=$(kubectl get gateway internal -n gateway -o jsonpath='{.status.addresses[0].value}')
  oip=$({ kubectl exec -n "$NS" deploy/radarr -- getent hosts radarr.local.elmurphy.com 2>/dev/null || true; } | awk '{ print $1; exit }')
  if [ -n "$oip" ] && [ "$oip" != "$gwip" ]; then
    check net.to-the-originals-by-their-dns-address-is-blocked "closed closed closed" "$(pod_nc "$oip" 443) $(pod_nc "$oip" 7878) $(pod_nc "$oip" 8989)"
  else
    echo "INFO radarr.local.elmurphy.com resolves to the Gateway or not at all in the cluster: no original to stay away from"
  fi
  podip=$(kubectl get pod -n "$NS" -l "app.kubernetes.io/name=$APP" -o jsonpath='{.items[0].status.podIP}')
  check net.from-radarr-to-the-server-is-blocked "000 000" "$(kubectl exec -n "$NS" deploy/radarr -- curl -s -o /dev/null -m 5 -w '%{http_code}' "http://$podip:7982/" 2>/dev/null || true) $(kubectl exec -n "$NS" deploy/radarr -- curl -s -o /dev/null -m 5 -w '%{http_code}' "http://$podip:7983/livez" 2>/dev/null || true)"

  echo "# a preview sync on the copy against the Radarr and Sonarr copies, compared with the original's last scheduled sync ($(kv last_scheduled_sync_day "$dir/record.txt"))"
  rh0=$(arr_hash radarr 7878)
  sh0=$(arr_hash sonarr 8989)
  n0=$(pod_log | wc -l | tr -d ' ')
  timeout 420 kubectl exec -n "$NS" "deploy/$APP" -- recyclarr sync --preview >"$WORK/preview.out" 2>&1 || true
  check preview.result "Instance radarr finished with status Succeeded; changes: none|Instance sonarr finished with status Succeeded; changes: none" \
    "$(sed -E 's/\x1b\[[0-9;]*m//g; s/^\[[^]]*\] //' "$WORK/preview.out" | grep '^Instance ' | LC_ALL=C sort | paste -sd'|' -)"
  sleep 2
  job_lines "$n0" >"$WORK/preview.lines"
  grep -E '^(radarr|sonarr): ' "$dir/last-sync.txt" >"$WORK/orig.lines" || true
  check preview.custom-format-lines-equal-the-originals "$(grep -E 'ustom [Ff]ormats' "$WORK/orig.lines" | paste -sd'|' -)" "$(grep -E 'ustom [Ff]ormats' "$WORK/preview.lines" | paste -sd'|' -)"
  check preview.lines-the-original-did-not-log 0 "$(LC_ALL=C comm -23 <(LC_ALL=C sort -u "$WORK/preview.lines") <(LC_ALL=C sort -u "$WORK/orig.lines") | wc -l | tr -d ' ')"
  check preview.leaves-the-radarr-and-sonarr-copies-unchanged "$rh0 $sh0" "$(arr_hash radarr 7878) $(arr_hash sonarr 8989)"
  if [ "${VERIFY_SYNC:-0}" = 1 ]; then
    echo "# VERIFY_SYNC=1: a real sync on the copy (it can only reach the copies), compared line by line with the original's last scheduled sync"
    if grep -q 'changes: none' "$WORK/preview.out" && ! grep -q -v 'changes: none' <(grep 'Instance ' "$WORK/preview.out"); then
      n0=$(pod_log | wc -l | tr -d ' ')
      timeout 420 kubectl exec -n "$NS" "deploy/$APP" -- recyclarr sync >"$WORK/sync.out" 2>&1 || true
      check sync.result "Instance radarr finished with status Succeeded; changes: none|Instance sonarr finished with status Succeeded; changes: none" \
        "$(sed -E 's/\x1b\[[0-9;]*m//g; s/^\[[^]]*\] //' "$WORK/sync.out" | grep '^Instance ' | LC_ALL=C sort | paste -sd'|' -)"
      sleep 2
      job_lines "$n0" >"$WORK/sync.lines"
      check "sync.instance-lines-equal-the-original's($(wc -l <"$WORK/orig.lines" | tr -d ' ') lines)" "$(h16 <"$WORK/orig.lines")" "$(h16 <"$WORK/sync.lines")"
      check sync.leaves-the-radarr-and-sonarr-copies-unchanged "$rh0 $sh0" "$(arr_hash radarr 7878) $(arr_hash sonarr 8989)"
    else
      check sync.skipped-because-the-preview-shows-changes no yes
    fi
  fi

  echo "# state on the volume against the dump (both rendered by this machine's sqlite3 in this run)"
  analyze "$dir/state.tar" "$WORK/dump.sum"
  check state.dump-summary-equals-record "$(h16 <"$dir/summary.txt")" "$(h16 <"$WORK/dump.sum")"
  if fetch_copy_state "$WORK/copy.tar"; then got=yes; else got=no; fi
  check state.read-with-unchanged-files yes "$got"
  analyze "$WORK/copy.tar" "$WORK/copy.sum"
  check state.integrity_check ok "$(sed -n 's/^integrity=//p' "$WORK/copy.sum")"
  check state.table-list "$(grep '^count\.' "$WORK/dump.sum" | cut -d= -f1 | h16)" "$(grep '^count\.' "$WORK/copy.sum" | cut -d= -f1 | h16)"
  check state.migrations-table "$(grep -E '^(count|sha)\.__ServerMigrationsHistory=' "$WORK/dump.sum" | h16)" "$(grep -E '^(count|sha)\.__ServerMigrationsHistory=' "$WORK/copy.sum" | h16)"
  check "state.mapping-files($(grep -c '^file\.' "$WORK/dump.sum") files)" "$(grep '^file\.' "$WORK/dump.sum" | h16)" "$(grep '^file\.' "$WORK/copy.sum" | h16)"
  added=
  for t in SyncJobs SyncJobInstances; do
    state_rows "$dir/state.tar" "$t" >"$WORK/dump.rows"
    state_rows "$WORK/copy.tar" "$t" >"$WORK/copy.rows"
    check "state.$t.dumped-rows-missing-or-different($(wc -l <"$WORK/dump.rows" | tr -d ' ') rows)" 0 "$(LC_ALL=C comm -23 "$WORK/dump.rows" "$WORK/copy.rows" | wc -l | tr -d ' ')"
    added="$added $t=+$(LC_ALL=C comm -13 "$WORK/dump.rows" "$WORK/copy.rows" | wc -l | tr -d ' ')"
  done
  rm -f "$WORK/dump.rows" "$WORK/copy.rows" "$WORK/copy.tar"
  echo "INFO job-history rows the copy added (its own previews and syncs; read in $COPY_TRIES attempt(s)):$added"

  echo "# the guide clone on the volume against the dump's hash list"
  pod_x sh -c 'cd /config && find resources -type f -exec sha256sum {} +' | LC_ALL=C sort >"$WORK/vol.sha"
  grep -v -E "$GUIDE_VOLATILE" "$dir/resources.sha" >"$WORK/dump.stable.sha" || true
  grep -v -E "$GUIDE_VOLATILE" "$WORK/vol.sha" >"$WORK/vol.stable.sha" || true
  check "resources.dumped-missing-or-different($(wc -l <"$WORK/dump.stable.sha" | tr -d ' ') files)" 0 "$(LC_ALL=C comm -23 "$WORK/dump.stable.sha" "$WORK/vol.stable.sha" | wc -l | tr -d ' ')"
  echo "INFO files under resources/ the copy added: $(LC_ALL=C comm -13 "$WORK/dump.stable.sha" "$WORK/vol.stable.sha" | wc -l | tr -d ' ')"
  echo "INFO guide files Recyclarr rewrites on each update attempt (state file, FETCH_HEAD, index): $(grep -c -E "$GUIDE_VOLATILE" "$dir/resources.sha" || true) in the dump, $(LC_ALL=C comm -23 <(grep -E "$GUIDE_VOLATILE" "$dir/resources.sha") <(grep -E "$GUIDE_VOLATILE" "$WORK/vol.sha") | wc -l | tr -d ' ') differ now; last update attempt succeeded: $(pod_x sh -c 'cat /config/resources/*/git/*.state.json' 2>/dev/null | jq -r '.last_attempt_succeeded' | paste -sd, -)"

  echo "# no key in any log"
  for f in RADARR_API_KEY SONARR_API_KEY RECYCLARR_API_KEY; do
    kubectl get secret "$APP" -n "$NS" -o jsonpath="{.data.$f}" | base64 -d
    echo
  done >"$WORK/keypat"
  check log.keys-in-the-pod-log 0 "$(pod_log | grep -c -F -f "$WORK/keypat" || true)"
  rm -f "$WORK/keypat"
  # shellcheck disable=SC2016  # expanded in the pod, from its own environment
  check log.files-on-the-volume-holding-a-key 0 "$(pod_x sh -c 'grep -r -l -F -e "$RADARR_API_KEY" -e "$SONARR_API_KEY" -e "$RECYCLARR_API_KEY" /config/logs 2>/dev/null | wc -l' | tr -d ' ')"
  echo "INFO warn and error lines in the pod log: $(pod_log | jq -R -r 'fromjson? | select(.level != "info" and .level != "debug" and .level != "trace") | .level' | sort | uniq -c | tr -s ' ' | paste -sd';' -)"
  echo "INFO working set (MiB, kubelet summary API): $(kubectl get --raw "/api/v1/nodes/$(kubectl get pod -n "$NS" -l "app.kubernetes.io/name=$APP" -o jsonpath='{.items[0].spec.nodeName}')/proxy/stats/summary" | jq -r --arg ns "$NS" --arg a "$APP" '[.pods[] | select(.podRef.namespace == $ns and (.podRef.name | startswith($a + "-"))) | (.memory.workingSetBytes / 1048576 | floor)] | join(", ")')"
  echo "verify took $(($(now) - t0)) s"
  if [ "$FAILS" -gt 0 ]; then echo "RESULT: $FAILS check(s) FAILED"; exit 1; fi
  echo "RESULT: all checks passed"
}

case "${1:-}" in
  dump) source_dump cmd_dump "${2:-}" "exited:$APP" ;;
  restore) shift; cmd_restore "$@" ;;
  dev-keys) shift; cmd_dev_keys "$@" ;;
  verify) shift; source_verify cmd_verify "$@" ;;
  *) usage ;;
esac
