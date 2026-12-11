#!/usr/bin/env bash
# Shared helpers for scripts/migrate/<service>.sh. Source this file; do not run it.

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

need() {
  local t
  for t in "$@"; do command -v "$t" >/dev/null || die "missing tool: $t"; done
}

# Run a command on the source host over SSH. The host comes from the
# environment so that no address is committed.
src_ssh() {
  : "${MIGRATE_SOURCE_HOST:?set MIGRATE_SOURCE_HOST to the SSH destination of docker-host}"
  ssh -n -o BatchMode=yes -o ConnectTimeout=8 "$MIGRATE_SOURCE_HOST" "$@"
}

# src_run <word>...: run the words as one remote command, quoted safely.
src_run() {
  local cmd
  printf -v cmd '%q ' "$@"
  src_ssh "$cmd"
}

# Flux suspend/resume through the documented spec.suspend field, so the
# helper needs no flux CLI. The field manager is the one the Flux docs give:
# without it the parent Kustomization (apps) re-applies the child's ks.yaml and
# removes the field, which un-suspends the app in the middle of a restore.
# https://fluxcd.io/flux/components/kustomize/kustomizations/#suspending-and-resuming
flux_set_suspend() {
  kubectl -n flux-system patch kustomization "$1" --field-manager=flux-client-side-apply \
    --type merge -p "{\"spec\":{\"suspend\":$2}}" >/dev/null
}
flux_suspend() { flux_set_suspend "$1" true; }
flux_resume() { flux_set_suspend "$1" false; }

# Check both namespace policy kinds before restoring a copy of the original's identity.
# Never treat a failed or timed-out list as an empty one.
refuse_cutover_egress() {
  local ns=$1 what=$2 policies
  policies=$(timeout 30 kubectl get ciliumnetworkpolicy,networkpolicy -n "$ns" -o name 2>/dev/null) ||
    die "cannot list policies in $ns; refusing to $what"
  [[ "$policies" != *egress-internet* ]] ||
    die "refusing to $what while an egress-internet policy is applied in $ns; remove it first"
}

FAILS=0
# check <name> <expected> <actual>: print one line and count mismatches.
check() {
  if [ "$2" = "$3" ]; then
    printf 'PASS %-34s expected=%s actual=%s\n' "$1" "$2" "$3"
  else
    printf 'FAIL %-34s expected=%s actual=%s\n' "$1" "$2" "$3"
    FAILS=$((FAILS + 1))
  fi
}

# Gateway access with verified TLS. The laptop cannot reach the dev cluster's
# LoadBalancer addresses, so on dev (Secret dev-ca exists) curl runs in a
# container on the dev Docker network and trusts the dev CA. Elsewhere plain
# curl is used.
#   gw_setup <fqdn> [gateway]  sets GW_HOST, GW_IP, MODE and WORK (a mode-700 temp
#                              dir; the caller removes it in its exit trap)
#   gw_curl [curl args...]     sends the header file $WORK/hdr when it exists
CURL_IMAGE=${CURL_IMAGE:-curlimages/curl:8.11.1}
WORK=
gw_setup() {
  GW_HOST=$1
  local gw=${2:-internal}
  GW_IP=$(kubectl get gateway "$gw" -n gateway -o jsonpath='{.status.addresses[0].value}')
  [ -n "$GW_IP" ] || die "gateway $gw has no address"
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
gw_curl() {
  local args=(-sS --max-time "${GW_MAX_TIME:-20}" --resolve "$GW_HOST:443:$GW_IP")
  if [ "$MODE" = dev ]; then
    [ -f "$WORK/hdr" ] && args+=(-H @/work/hdr)
    docker run --rm --name "home-infra-dev-verify-curl-$$-$RANDOM" --network home-infra-dev \
      -v "$WORK:/work:ro" "$CURL_IMAGE" "${args[@]}" --cacert /work/ca.crt "$@"
  else
    [ -f "$WORK/hdr" ] && args+=(-H "@$WORK/hdr")
    curl "${args[@]}" "$@"
  fi
}

# on_claim <namespace> <workload> <directory in its container> <claim>: yes when the mount that
# holds the directory (the longest mount point that is a prefix of it) comes from the claim's
# volume. An image that declares a VOLUME below the path a claim is mounted at gets a
# per-container scratch volume there instead, and the data is lost with the container.
# shellcheck disable=SC2016  # an awk program
MOUNT_AWK='{ m = $5; if (m == d || index(d, m "/") == 1) { if (length(m) > best) { best = length(m); root = $4 } } } END { print root }'
on_claim() {
  local pv root
  pv=$(kubectl get pvc "$4" -n "$1" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)
  root=$({ kubectl exec -n "$1" "$2" -- cat /proc/self/mountinfo 2>/dev/null || true; } | awk -v d="$3" "$MOUNT_AWK")
  if [ -n "$pv" ] && [[ "$root" == *"$pv"* ]]; then echo yes; else echo no; fi
}

# Cold cutover: inspect stopped containers without exec. Compare the container
# identity and timestamps as well as its state to detect a restart between reads.
SOURCE_STOPPED=${SOURCE_STOPPED:-0}
source_validate_mode() {
  case $SOURCE_STOPPED in 0|1) ;; *) die 'SOURCE_STOPPED must be 0 or 1' ;; esac
}
# Source reads for dumps. A read that fails, or ends early with status 0, must
# never be published, and bytes from a failed attempt must never reach the caller.
# Cold mode (the original is stopped) makes one attempt; default mode up to three.
src_tries() { if [ "$SOURCE_STOPPED" = 1 ]; then echo 1; else echo 3; fi; }

# src_capture <file> <word>...: run the words on the source with stdout to
# <file>.part; move it to <file> only when the read succeeded and wrote bytes.
src_capture() {
  local out=$1 tries i
  shift
  tries=$(src_tries)
  for ((i = 1; i <= tries; i++)); do
    if src_run "$@" >"$out.part" 2>/dev/null && [ -s "$out.part" ]; then
      mv -f "$out.part" "$out" || { rm -f "$out.part"; return 1; }
      return 0
    fi
    rm -f "$out.part"
    if [ "$i" -lt "$tries" ]; then sleep 2; fi
  done
  return 1
}

# src_framed <word>...: run the words on the source and print their text output
# without the last line, which must be exactly `.complete` (the remote command
# prints it after everything else has succeeded). Text only: no NUL bytes.
# Empty content before the marker is valid; a missing marker is not.
src_framed() {
  local tries i text
  tries=$(src_tries)
  for ((i = 1; i <= tries; i++)); do
    if text=$(src_run "$@" 2>/dev/null); then
      if [ "$text" = .complete ]; then return 0; fi
      if [[ "$text" == *$'\n'.complete ]]; then
        printf '%s\n' "${text%$'\n'.complete}"
        return 0
      fi
    fi
    if [ "$i" -lt "$tries" ]; then sleep 2; fi
  done
  return 1
}

# tar_complete <file>: every member header and its data are present and the
# archive ends with two zero blocks followed only by zero padding. `tar -t`
# accepts an archive cut at a member boundary; this does not.
tar_complete() {
  python3 -I -c '
import sys, tarfile
path = sys.argv[1]
try:
    with tarfile.open(path, "r:") as archive:
        for _ in archive:
            pass
        end = archive.offset
except (tarfile.TarError, OSError, EOFError):
    sys.exit(1)
with open(path, "rb") as f:
    f.seek(end)
    rest = f.read()
sys.exit(0 if len(rest) >= 1024 and rest.count(0) == len(rest) else 1)
' "$1"
}

# One complete inspect line: status, id, two timestamps, restart count. A reply cut
# short must not count as a state: two equal cut replies would compare equal.
source_state_complete() {
  local ts='[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?Z'
  local line="^[a-z]+ [0-9a-f]{64} $ts $ts [0-9]+\$"
  [[ "$1" =~ $line ]]
}
# One read of the original's state. The format ends with a literal marker so a
# reply cut inside the restart count (`1` of `10`) is refused.
source_state() {
  local format='{{.State.Status}} {{.Id}} {{.State.StartedAt}} {{.State.FinishedAt}} {{.RestartCount}} .complete'
  local state
  state=$(src_run docker inspect --format "$format" "$1" 2>/dev/null) || return 1
  [[ "$state" == *' .complete' ]] || return 1
  state=${state% .complete}
  source_state_complete "$state" || return 1
  printf '%s\n' "$state"
}
source_guard() {
  local spec state name want
  for spec; do
    name=${spec#*:}
    want=${spec%%:*}
    state=$(source_state "$name") || die "$name: no complete state from the original; refusing cold dump"
    [[ "$state" == "$want "* ]] || die "$name: original must be $want; refusing cold dump"
    printf '%s\n' "$state"
  done
}
source_check_exited() {
  local name state actual
  for name; do
    state=$(source_state "$name" || source_state "$name") || state=unavailable
    actual=${state%% *}
    check "$name.original-is-exited" exited "$actual"
  done
}
source_image() { src_run docker inspect --format '{{.Config.Image}}' "$1" 2>/dev/null; }
source_image_tag() {
  local image=${1%%@*}
  [[ ${image##*/} == *:* ]] || die 'cold dump requires a versioned source image'
  printf '%s\n' "${image##*:}"
}

# Refuse before touching the destination. Stage locally so a failed transfer or
# an original that changed state cannot publish a partial cold dump.
source_dump() (
  local fn=$1 dir=$2 before after stage
  shift 2
  source_validate_mode
  if [ "$SOURCE_STOPPED" = 0 ]; then "$fn" "$dir"; return; fi
  [ -n "$dir" ] || usage
  before=$(source_guard "$@") || exit 1
  umask 077
  mkdir -p "$dir"
  [ -z "$(find "$dir" -mindepth 1 -maxdepth 1 -print -quit)" ] || die 'cold dump destination must be empty'
  stage=$(mktemp -d "$dir/.cold.XXXXXX")
  trap 'rm -rf -- "$stage"' EXIT
  ("$fn" "$stage")
  after=$(source_guard "$@") || exit 1
  [ "$before" = "$after" ] || die 'original container state changed during cold dump'
  printf 'source_stopped=1\n' >>"$stage/record.txt"
  mv -- "$stage"/* "$dir/"
)

source_verify() {
  (source_validate_mode; "$@") | {
    local line result=0
    while IFS= read -r line; do
      printf '%s\n' "$line"
      case $line in RESULT:*) result=1 ;; esac
    done
    if [ -n "$line" ]; then
      printf '%s' "$line"
      case $line in RESULT:*) result=1 ;; esac
      [ "$result" = 1 ] || printf '\n'
    fi
    if [ "$result" = 0 ]; then echo 'RESULT: verify aborted'; fi
  }
  return "${PIPESTATUS[0]}"
}

# On clean SQLite shutdown the WAL/index can disappear. Missing mandatory
# members still fail; carry a WAL if it is present (including after a crash).
source_sqlite_files() {
  # shellcheck disable=SC2016 # the script expands on the source host
  src_run sudo -n sh -c 'mode=$1; cd "$2" || exit; shift 2
    n=$#
    while [ "$n" -gt 0 ]; do
      f=$1; shift; n=$((n-1))
      if [ ! -e "$f" ]; then
        case "$f" in *-wal|*-shm) continue;; *) exit 1;; esac
      fi
      if [ "$mode" = state ]; then
        size=$(stat -c %s "$f") && mtime=$(stat -c %.9Y "$f") && sum=$(sha256sum <"$f") || exit 1
        printf "%s %s %s %s\n" "$f" "$size" "$mtime" "${sum%% *}"
      else
        set -- "$@" "$f"
      fi
    done
    if [ "$mode" = tar ]; then exec tar -cf - -- "$@"; fi' _ "$@" 2>/dev/null
}
