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
