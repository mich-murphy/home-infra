#!/usr/bin/env bash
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

is_short_relative_path() {
  local path=$1
  [[ ${path} == "." || ${path} == ".." || ${path} == ./* || ${path} == ../* ]]
}

is_literal_relative_path() {
  local path=$1
  [[ -n ${path} && ${path} != /* && ${path} != '~'* && ! ${path} =~ ^\$(\{|[a-zA-Z_]) ]]
}

check_compose_file() {
  local compose_file=$1
  local stack=$2
  local failed=0

  # shellcheck disable=SC2016
  if ! yq -r -0 -N '
    explode(.) | .services | to_entries | .[] | .key as $service | .value.volumes[]? |
    ((select(tag == "!!str") | [$service, "short", "", ., ""]),
     (select(tag == "!!map") | [$service, "long", (.type // ""), (.source // ""), (.bind.propagation // "")])) | .[]
  ' "${compose_file}" > "${tmp_dir}/mounts"; then
    return 1
  fi

  local service kind vtype source prop label relative
  while IFS= read -r -d '' service && IFS= read -r -d '' kind &&
    IFS= read -r -d '' vtype && IFS= read -r -d '' source && IFS= read -r -d '' prop; do
    label=${stack}/${service}
    relative=0
    if [[ ${kind} == "short" ]]; then
      source=${source%%:*}
      if [[ ${source} == /mnt/* ]]; then
        echo "${label}: NFS bind '${source}' must use long syntax (type: bind) with bind.propagation: rslave" >&2
        failed=1
      fi
      if is_short_relative_path "${source}"; then
        relative=1
      fi
    else
      if [[ ${source} == /mnt/* ]]; then
        if [[ ${prop} != "rslave" ]]; then
          echo "${label}: NFS bind '${source}' must set bind.propagation: rslave (got '${prop:-unset}')" >&2
          failed=1
        elif [[ ${vtype} != "bind" ]]; then
          echo "${label}: NFS bind '${source}' must set type: bind (got '${vtype:-unset}')" >&2
          failed=1
        fi
      fi
      if [[ ${vtype} == "bind" ]] && is_literal_relative_path "${source}"; then
        relative=1
      fi
    fi
    if [[ ${stack} != "init" && ${relative} -eq 1 ]]; then
      echo "${label}: relative bind '${source}' breaks when Portainer reclones the Git stack; use inline configs or a stable read-only bind under /srv/portainer/portainer-compose-unpacker/stacks" >&2
      failed=1
    fi
  done < "${tmp_dir}/mounts"

  return "${failed}"
}

check_repo() {
  local root=$1
  local failed=0
  local compose_file stack

  if ! find "${root}/docker/" -mindepth 2 -maxdepth 2 -name compose.yml -print0 | sort -z > "${tmp_dir}/compose-files"; then
    return 1
  fi

  while IFS= read -r -d '' compose_file; do
    stack=${compose_file%/*}
    stack=${stack##*/}
    if ! check_compose_file "${compose_file}" "${stack}"; then
      failed=1
    fi
  done < "${tmp_dir}/compose-files"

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
