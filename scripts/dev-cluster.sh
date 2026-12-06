#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
NAME=home-infra-dev
STATE=${DEV_CLUSTER_STATE:-$ROOT/.dev-cluster}
export DOCKER_HOST=${DOCKER_HOST:-unix://$HOME/.orbstack/run/docker.sock}
export KUBECONFIG=$STATE/kubeconfig
export TALOSCONFIG=$STATE/talosconfig
CP=$NAME-controlplane-1
CILIUM_DIR=$ROOT/kubernetes/infrastructure/controllers/cilium
REGISTRY=$NAME-registry
REGISTRY_IP=10.5.0.5
REGISTRY_IMAGE=registry:3@sha256:82f6ff4a7f982960c8aa51617fea3aabc485df6e55cce80d22deb1de36f1bc3c
FLUX_OPERATOR_VERSION=0.64.0
CILIUM_VERSION=$(awk '$1=="version:"{print $2}' "$CILIUM_DIR/helmrelease.yaml")

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

require_tools() {
  local t
  for t in docker talosctl kubectl helm flux; do
    command -v "$t" >/dev/null || die "missing tool: $t (nix shell nixpkgs#talosctl nixpkgs#kubectl nixpkgs#kubernetes-helm nixpkgs#fluxcd)"
  done
}

port() { docker port "$CP" "$1/tcp" | head -n1 | sed 's/.*://'; }
talos() { talosctl -n 10.5.0.2 -e "127.0.0.1:$(port 50000)" "$@"; }
cluster_exists() { docker inspect "$CP" >/dev/null 2>&1; }

wait_for() { # description timeout-seconds command...
  local what=$1 limit=$2 i=0
  shift 2
  until "$@" >/dev/null 2>&1; do
    i=$((i + 2))
    [ "$i" -le "$limit" ] || die "timed out waiting for $what"
    sleep 2
  done
}

write_kubeconfig() {
  talos kubeconfig "$KUBECONFIG" --force
  kubectl config set-cluster "$(kubectl config view -o jsonpath='{.clusters[0].name}')" \
    --server "https://127.0.0.1:$(port 6443)" >/dev/null
}

create_cluster() {
  mkdir -p "$STATE"
  log "creating Talos cluster $NAME"
  # 10GiB: with every app deployed the node stalled at a 6GiB limit (about 7.5 GiB in use).
  talosctl cluster create docker --name "$NAME" --workers 0 \
    --cpus-controlplanes 4 --memory-controlplanes 10GiB \
    --state "$STATE/talos" --talosconfig-destination "$TALOSCONFIG" \
    --config-patch @"$ROOT/scripts/dev-cluster/patches/cni-none-no-kubeproxy.yaml" \
    >"$STATE/create.log" 2>&1 &
  local pid=$!
  # create blocks until a CNI exists, so stop it once the API answers
  wait_for "Talos API" 120 talos version
  wait_for "kubeconfig" 120 write_kubeconfig
  wait_for "node registration" 150 kubectl get node "$CP"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  talos patch mc --patch @"$ROOT/scripts/dev-cluster/patches/untaint-cp.yaml" >/dev/null
  # the patch only affects registration; the node already carries the taint
  kubectl taint node "$CP" node-role.kubernetes.io/control-plane:NoSchedule- >/dev/null 2>&1 || true
}

install_cilium() {
  if helm status cilium -n kube-system >/dev/null 2>&1; then
    log "cilium release already present"
    return
  fi
  log "installing gateway api crds and cilium $CILIUM_VERSION"
  kubectl apply --server-side -k "$ROOT/kubernetes/infrastructure/crds" >/dev/null
  helm install cilium cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" \
    -n kube-system --values "$CILIUM_DIR/values.yaml" --wait --timeout 170s >/dev/null
  wait_for "node Ready" 120 kubectl wait --for=condition=Ready "node/$CP" --timeout=2s
}

ensure_registry() {
  docker inspect "$REGISTRY" >/dev/null 2>&1 && return
  log "starting local registry $REGISTRY"
  docker run -d --name "$REGISTRY" --network "$NAME" --ip "$REGISTRY_IP" \
    -p 127.0.0.1::5000 "$REGISTRY_IMAGE" >/dev/null
}

push_artifact() {
  local port stage=$STATE/artifact
  port=$(docker port "$REGISTRY" 5000/tcp | head -n1 | sed 's/.*://')
  rm -rf "$stage"
  mkdir -p "$stage"
  cp -R "$ROOT/kubernetes" "$stage/kubernetes"
  # kubernetes/apps/recyclarr builds its ConfigMap from these files.
  mkdir -p "$stage/docker"
  cp -R "$ROOT/docker/recyclarr" "$stage/docker/recyclarr"
  flux push artifact "oci://127.0.0.1:$port/home-infra:dev" --path "$stage" \
    --source local-working-tree --revision "dev@sha1:$(git -C "$ROOT" rev-parse HEAD)" \
    --insecure-registry >/dev/null
}

install_flux() {
  if ! helm status flux-operator -n flux-system >/dev/null 2>&1; then
    log "installing flux operator $FLUX_OPERATOR_VERSION"
    helm install flux-operator oci://ghcr.io/controlplaneio-fluxcd/charts/flux-operator \
      --version "$FLUX_OPERATOR_VERSION" -n flux-system --create-namespace --wait --timeout 170s >/dev/null
  fi
  kubectl apply -k "$ROOT/kubernetes/bootstrap/dev" >/dev/null
}

wait_platform() {
  log "waiting for Flux to reconcile the platform"
  wait_for "FluxInstance" 150 kubectl -n flux-system get kustomization apps
  kubectl -n flux-system wait kustomization --all --for=condition=Ready --timeout=600s >/dev/null
  kubectl wait helmrelease --all -A --for=condition=Ready --timeout=300s >/dev/null
}

cmd_up() {
  require_tools
  cluster_exists || create_cluster
  [ -s "$KUBECONFIG" ] || write_kubeconfig
  install_cilium
  ensure_registry
  push_artifact
  install_flux
  wait_platform
  log "kubeconfig: $KUBECONFIG"
}

cmd_sync() {
  require_tools
  push_artifact
  kubectl -n flux-system annotate --overwrite ocirepository/flux-system \
    "reconcile.fluxcd.io/requestedAt=$(date +%s)" >/dev/null
}

cmd_down() {
  require_tools
  docker rm -f "$REGISTRY" >/dev/null 2>&1 || true
  talosctl cluster destroy --name "$NAME" --state "$STATE/talos" || true
  rm -rf "$STATE"
}

cmd_status() {
  kubectl get nodes
  flux get all -A
}

case "${1:-}" in
  up) cmd_up ;;
  down) cmd_down ;;
  sync) cmd_sync ;;
  status) cmd_status ;;
  *) die "usage: $0 up|down|sync|status" ;;
esac
