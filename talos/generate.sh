#!/usr/bin/env bash
# Usage: generate.sh <secrets-bundle> <output-dir>
set -euo pipefail
umask 077

[ "$#" -eq 2 ] || { echo "usage: $0 <secrets-bundle> <output-dir>" >&2; exit 2; }
secrets=$1
out=$2

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
endpoint=https://10.77.20.20:6443
cluster=home
k8s=1.37.1

[ -f "$secrets" ] || { echo "secrets bundle not found: $secrets" >&2; exit 1; }
command -v talosctl >/dev/null || { echo "talosctl not on PATH" >&2; exit 1; }

mkdir -p "$out"
out=$(cd "$out" && pwd)
secrets=$(cd "$(dirname "$secrets")" && pwd)/$(basename "$secrets")

for path in "$out" "$secrets"; do
  dir=$(dirname "$path")
  if top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) && [ -n "$(git -C "$top" ls-files -- "$path")" ]; then
    echo "refusing: $path is a tracked path" >&2
    exit 1
  fi
done
if top=$(git -C "$out" rev-parse --show-toplevel 2>/dev/null) && ! git -C "$top" check-ignore -q "$out/controlplane.yaml"; then
  echo "refusing: $out is inside a git repository and not ignored" >&2
  exit 1
fi

patches=()
for p in "$here"/patches/*.yaml; do
  patches+=(--config-patch-control-plane "@$p")
done

talosctl gen config "$cluster" "$endpoint" \
  --with-secrets "$secrets" \
  --kubernetes-version "$k8s" \
  --with-docs=false --with-examples=false \
  "${patches[@]}" \
  --output "$out" --force >/dev/null

rm -f "$out/worker.yaml"
talosctl validate --config "$out/controlplane.yaml" --mode metal
echo "wrote $out/controlplane.yaml and $out/talosconfig (not printed: contains secrets)"
