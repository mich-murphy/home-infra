#!/usr/bin/env bash
# Offline check: build every Flux Kustomization path for a cluster, apply the
# cluster's postBuild.substitute values as Flux would, then kubeconform -strict.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
CATALOG='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
status=0
sep=$'\001'

for cluster in "${@:-dev prod}"; do
  for c in $cluster; do
    kfile=$ROOT/kubernetes/clusters/$c/kustomization.yaml
    sedargs=()
    while read -r key value; do
      case $value in
      \"*\") value=${value#\"} value=${value%\"} ;;
      \'*\') value=${value#\'} value=${value%\'} ;;
      esac
      sedargs+=(-e "s${sep}\${${key%:}}${sep}${value}${sep}g")
    done < <(grep -E '^ {12}([A-Z0-9_]+|quote): ' "$kfile" | sed 's/^ *//')
    app_paths=(apps)
    if [[ $c == prod ]]; then
      app_paths+=(clusters/prod/apps)
    fi
    for p in clusters/"$c" infrastructure/crds infrastructure/controllers \
      infrastructure/configs/"$c" "${app_paths[@]}" $(cd "$ROOT/kubernetes" && ls -d apps/*/app) bootstrap/"$c"; do
      echo "== $c: kubernetes/$p"
      # Flux builds with load restrictions off inside the source root (fluxcd/pkg
      # kustomize.Build), which apps/recyclarr relies on to read docker/recyclarr.
      kustomize build --load-restrictor LoadRestrictionsNone "$ROOT/kubernetes/$p" | sed "${sedargs[@]}" |
        kubeconform -strict -ignore-missing-schemas -summary \
          -schema-location default -schema-location "$CATALOG" - || status=1
    done
  done
done
exit $status
