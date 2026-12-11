#!/usr/bin/env bash
# Enforce immutable Docker image tag+digest pinning and forbid privileged or
# host-namespace container settings across all Compose stacks.
set -euo pipefail

script_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
target_root=${script_root}
run_fixtures=1

if [[ ${1:-} == "--root" ]]; then
  if [[ -z ${2:-} ]]; then
    echo "Usage: tests/docker-image-and-isolation.sh [--root DIR]" >&2
    exit 2
  fi
  target_root=$2
  run_fixtures=0
elif [[ $# -gt 0 ]]; then
  echo "Usage: tests/docker-image-and-isolation.sh [--root DIR]" >&2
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

check_image_ref() {
  local label=$1
  local image=$2

  if [[ -z ${image} ]]; then
    echo "${label}: service must specify a pinned image reference" >&2
    return 1
  fi

  if [[ ! ${image} =~ ^(.+)@sha256:[0-9a-f]{64}$ ]]; then
    echo "${label}: image '${image}' must pin an immutable @sha256:<64-hex> digest" >&2
    return 1
  fi

  local before_digest=${BASH_REMATCH[1]}
  local last_segment=${before_digest##*/}
  if [[ ${last_segment} != *:* ]]; then
    echo "${label}: image '${image}' must include an explicit version tag before @sha256:" >&2
    return 1
  fi

  local tag=${last_segment#*:}
  # Portainer EE publishes its supported release stream under the :lts tag
  # pinned by digest; every other image must carry a versioned tag.
  if [[ ${label} == "init/portainer" && ${tag} == "lts" ]]; then
    return 0
  fi

  case "${tag}" in
    latest|nightly|edge|dev|develop|main|master)
      echo "${label}: image tag '${tag}' is floating; pin an exact version tag with @sha256:<digest>" >&2
      return 1
      ;;
  esac

  if [[ ! ${tag} =~ [0-9] ]]; then
    echo "${label}: image tag '${tag}' has no version number (e.g. bare '${tag}'); pin an exact version tag with @sha256:<digest>" >&2
    return 1
  fi

  return 0
}

check_compose_file() {
  local compose_file=$1
  local stack=$2
  local failed=0

  local services service
  mapfile -t services < <(yq -r 'explode(.) | .services | keys | .[]?' "${compose_file}")
  for service in "${services[@]}"; do
    export POLICY_SERVICE=${service}
    local label=${stack}/${service}

    local image
    image=$(yq -r 'explode(.) | .services[strenv(POLICY_SERVICE)].image // ""' "${compose_file}")
    if ! check_image_ref "${label}" "${image}"; then
      failed=1
    fi

    if yq -e 'explode(.) | .services[strenv(POLICY_SERVICE)].privileged == true' "${compose_file}" >/dev/null 2>&1; then
      echo "${label}: privileged: true is forbidden; grant only the minimal required devices or capabilities" >&2
      failed=1
    fi

    local net_mode
    net_mode=$(yq -r 'explode(.) | .services[strenv(POLICY_SERVICE)].network_mode // ""' "${compose_file}")
    if [[ ${net_mode} == "host" ]]; then
      echo "${label}: network_mode: host bypasses Docker network isolation and DOCKER-USER filtering; attach to a bridge network" >&2
      failed=1
    fi

    local ns_field ns_val
    for ns_field in pid ipc uts; do
      export POLICY_FIELD=${ns_field}
      ns_val=$(yq -r 'explode(.) | .services[strenv(POLICY_SERVICE)][strenv(POLICY_FIELD)] // ""' "${compose_file}")
      if [[ ${ns_val} == "host" ]]; then
        echo "${label}: ${ns_field}: host shares a host kernel namespace and is forbidden" >&2
        failed=1
      fi
    done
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
    local name=$1 expected=$2
    local fixture=${tmp_dir}/${name}.yml
    cat >"${fixture}"
    if check_compose_file "${fixture}" fixture >"${tmp_dir}/${name}.out" 2>&1; then
      echo "ERROR: expected fixture '${name}' to fail" >&2
      failed=1
    elif ! grep -q -- "${expected}" "${tmp_dir}/${name}.out"; then
      echo "ERROR: fixture '${name}' failed without '${expected}':" >&2
      cat "${tmp_dir}/${name}.out" >&2
      failed=1
    fi
  }

  expect_fail missing-digest 'must pin an immutable @sha256:' <<'YAML'
services:
  app:
    image: lscr.io/linuxserver/qbittorrent:latest
YAML

  expect_fail missing-tag 'must include an explicit version tag before @sha256:' <<'YAML'
services:
  db:
    image: mariadb@sha256:b1c7bf836e64ed9406a8984af29509f40089d55cea14b32f12c4726a1f17104b
YAML

  expect_fail floating-os-tag 'has no version number' <<'YAML'
services:
  redis:
    image: redis:alpine@sha256:09160599abd229764c0fb44cb6be640294e1d360a54b19985ab4843dcf2d90f1
YAML

  expect_fail floating-latest-with-digest 'is floating; pin an exact version tag' <<'YAML'
services:
  app:
    image: nginx:latest@sha256:09160599abd229764c0fb44cb6be640294e1d360a54b19985ab4843dcf2d90f1
YAML

  expect_fail privileged-true 'privileged: true is forbidden' <<'YAML'
services:
  app:
    image: nginx:1.27.4@sha256:09160599abd229764c0fb44cb6be640294e1d360a54b19985ab4843dcf2d90f1
    privileged: true
YAML

  expect_fail network-mode-host 'network_mode: host bypasses Docker network isolation' <<'YAML'
services:
  plex:
    image: plexinc/pms-docker:1.43.6@sha256:09160599abd229764c0fb44cb6be640294e1d360a54b19985ab4843dcf2d90f1
    network_mode: host
YAML

  expect_fail pid-host 'pid: host shares a host kernel namespace' <<'YAML'
services:
  app:
    image: nginx:1.27.4@sha256:09160599abd229764c0fb44cb6be640294e1d360a54b19985ab4843dcf2d90f1
    pid: host
YAML
fi

if [[ ${failed} -ne 0 ]]; then
  exit 1
fi
echo "Docker image pinning and host-isolation policy checks passed."
