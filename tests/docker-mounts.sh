#!/usr/bin/env bash
# Enforce NFS bind propagation (rslave) and forbid relative ./ binds in
# Portainer-managed Compose stacks.
set -euo pipefail

script_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
target_root=${script_root}
run_fixtures=1

if [[ ${1:-} == "--root" ]]; then
  if [[ -z ${2:-} ]]; then
    echo "Usage: tests/docker-mounts.sh [--root DIR]" >&2
    exit 2
  fi
  target_root=$2
  run_fixtures=0
elif [[ $# -gt 0 ]]; then
  echo "Usage: tests/docker-mounts.sh [--root DIR]" >&2
  exit 2
fi

for command in find yq; do
  if ! command -v "${command}" >/dev/null 2>&1; then
    echo "ERROR: required command not found: ${command}" >&2
    exit 2
  fi
done

tmp_dir=$(mktemp -d)
trap 'rm -rf -- "${tmp_dir}"' EXIT

is_relative_path() {
  local path=$1
  [[ ${path} == "." || ${path} == ".." || ${path} == ./* || ${path} == ../* ]]
}

check_compose_file() {
  local compose_file=$1
  local stack=$2
  local failed=0

  local services service
  mapfile -t services < <(yq -r 'explode(.) | .services | keys | .[]?' "${compose_file}")
  for service in "${services[@]}"; do
    export MOUNT_SERVICE=${service}
    local label=${stack}/${service}
    local kind vtype source prop

    while IFS=$'\t' read -r kind vtype source prop; do
      [[ -z ${kind} ]] && continue

      if [[ ${kind} == "short" ]]; then
        # Short syntax is SOURCE:TARGET[:OPTIONS]; extract the source segment.
        source=${vtype%%:*}
        if [[ ${source} == /mnt/* ]]; then
          echo "${label}: NFS bind '${source}' must use long syntax (type: bind) with bind.propagation: rslave" >&2
          failed=1
        fi
        if [[ ${stack} != "init" ]] && is_relative_path "${source}"; then
          echo "${label}: relative bind '${source}' breaks when Portainer reclones the Git stack; use inline configs or a stable read-only bind under /srv/portainer/portainer-compose-unpacker/stacks" >&2
          failed=1
        fi
      elif [[ ${kind} == "long" ]]; then
        if [[ ${source} == /mnt/* && ${prop} != "rslave" ]]; then
          echo "${label}: NFS bind '${source}' must set bind.propagation: rslave (got '${prop:-unset}')" >&2
          failed=1
        fi
        if [[ ${stack} != "init" && ${vtype} == "bind" ]] && is_relative_path "${source}"; then
          echo "${label}: relative bind '${source}' breaks when Portainer reclones the Git stack; use inline configs or a stable read-only bind under /srv/portainer/portainer-compose-unpacker/stacks" >&2
          failed=1
        fi
      fi
    done < <(
      yq -r '
        explode(.) | .services[strenv(MOUNT_SERVICE)].volumes // [] | .[] |
        (if tag == "!!str" then
          "short\t" + .
        else
          "long\t" + (.type // "") + "\t" + (.source // "") + "\t" + (.bind.propagation // "")
        end)
      ' "${compose_file}"
    )
  done

  return "${failed}"
}

check_repo() {
  local root=$1
  local failed=0
  local compose_file stack

  while IFS= read -r compose_file; do
    stack=$(basename "$(dirname "${compose_file}")")
    if ! check_compose_file "${compose_file}" "${stack}"; then
      failed=1
    fi
  done < <(find "${root}/docker" -mindepth 2 -maxdepth 2 -name compose.yml -print | sort)

  return "${failed}"
}

failed=0
if ! check_repo "${target_root}"; then
  failed=1
fi

if [[ ${run_fixtures} -eq 1 ]]; then
  expect_fail() {
    local name=$1 stack=$2 expected=$3
    local fixture=${tmp_dir}/${name}.yml
    cat >"${fixture}"
    if check_compose_file "${fixture}" "${stack}" >"${tmp_dir}/${name}.out" 2>&1; then
      echo "ERROR: expected fixture '${name}' to fail" >&2
      failed=1
    elif ! grep -q -- "${expected}" "${tmp_dir}/${name}.out"; then
      echo "ERROR: fixture '${name}' failed without '${expected}':" >&2
      cat "${tmp_dir}/${name}.out" >&2
      failed=1
    fi
  }

  expect_fail short-nfs-bind nextcloud 'must use long syntax (type: bind) with bind.propagation: rslave' <<'YAML'
services:
  nextcloud:
    volumes:
      - /mnt/nextcloud/nextcloud-data:/var/www/html/data
YAML

  expect_fail long-nfs-missing-rslave nextcloud 'must set bind.propagation: rslave' <<'YAML'
services:
  nextcloud:
    volumes:
      - type: bind
        source: /mnt/nextcloud/nextcloud-data
        target: /var/www/html/data
YAML

  expect_fail portainer-short-relative recyclarr 'breaks when Portainer reclones the Git stack' <<'YAML'
services:
  recyclarr:
    volumes:
      - ./recyclarr.yml:/config/recyclarr.yml:ro
YAML

  expect_fail portainer-long-relative recyclarr 'breaks when Portainer reclones the Git stack' <<'YAML'
services:
  recyclarr:
    volumes:
      - type: bind
        source: ./settings.yml
        target: /config/settings.yml
        read_only: true
YAML
fi

if [[ ${failed} -ne 0 ]]; then
  exit 1
fi
echo "Docker NFS rslave and Portainer bind-mount hygiene checks passed."
