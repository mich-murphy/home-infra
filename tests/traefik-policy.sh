#!/usr/bin/env bash
# Enforce Traefik static config, dynamic router allowlists, and Compose route
# middleware invariants.
set -euo pipefail

script_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
target_root=${script_root}
run_fixtures=1

if [[ ${1:-} == "--root" ]]; then
  if [[ -z ${2:-} ]]; then
    echo "Usage: tests/traefik-policy.sh [--root DIR]" >&2
    exit 2
  fi
  target_root=$2
  run_fixtures=0
elif [[ $# -gt 0 ]]; then
  echo "Usage: tests/traefik-policy.sh [--root DIR]" >&2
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

is_valid_admin_tailnet_cidr() {
  local cidr=$1
  if [[ ${cidr} == "10.77.1.0/24" ]]; then
    return 0
  fi
  # Admin Tailscale devices must be pinned as individual /32 hosts inside
  # Tailscale's CGNAT block (100.64.0.0/10: second octet 64..127).
  if [[ ${cidr} =~ ^100\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/32$ ]]; then
    local o2=${BASH_REMATCH[1]}
    local o3=${BASH_REMATCH[2]}
    local o4=${BASH_REMATCH[3]}
    if (( o2 >= 64 && o2 <= 127 && o3 <= 255 && o4 <= 255 )); then
      return 0
    fi
  fi
  return 1
}

check_static_config() {
  local file=$1
  local failed=0

  if [[ ! -r ${file} ]]; then
    echo "traefik.yml: file not found at ${file}" >&2
    return 1
  fi

  if yq -e '.serversTransport.insecureSkipVerify == true' "${file}" >/dev/null 2>&1; then
    echo "traefik.yml: global serversTransport.insecureSkipVerify must not be true; scope insecure TLS to a named serversTransport in traefik-dynamic.yml" >&2
    failed=1
  fi

  if yq -e '.api.debug == true' "${file}" >/dev/null 2>&1; then
    echo "traefik.yml: api.debug must not be true; remove api.debug from static config" >&2
    failed=1
  fi

  if ! yq -e '.providers.docker.exposedByDefault == false' "${file}" >/dev/null 2>&1; then
    echo "traefik.yml: providers.docker.exposedByDefault must be false" >&2
    failed=1
  fi

  local endpoint
  endpoint=$(yq -r '.providers.docker.endpoint // ""' "${file}")
  if [[ ! ${endpoint} =~ ^tcp://docker-socket-proxy:[0-9]+$ ]]; then
    echo "traefik.yml: providers.docker.endpoint must target docker-socket-proxy (got '${endpoint}')" >&2
    failed=1
  fi

  return "${failed}"
}

check_dynamic_config() {
  local file=$1
  local failed=0

  if [[ ! -r ${file} ]]; then
    echo "traefik-dynamic.yml: file not found at ${file}" >&2
    return 1
  fi

  # Check mgmt-and-tailnet-only middleware.
  local admin_ranges
  mapfile -t admin_ranges < <(yq -r '.http.middlewares["mgmt-and-tailnet-only"].ipAllowList.sourceRange[]?' "${file}")
  if [[ ${#admin_ranges[@]} -eq 0 ]]; then
    echo "traefik-dynamic.yml: middleware mgmt-and-tailnet-only must define ipAllowList.sourceRange with MGMT and /32 admin Tailscale IPs" >&2
    failed=1
  else
    local cidr
    for cidr in "${admin_ranges[@]}"; do
      if ! is_valid_admin_tailnet_cidr "${cidr}"; then
        echo "traefik-dynamic.yml: mgmt-and-tailnet-only sourceRange '${cidr}' is too broad; allow only 10.77.1.0/24 and individual /32 admin Tailscale IPs (100.64.0.0/10)" >&2
        failed=1
      fi
    done
  fi

  # Check kds-media-only middleware excludes KDS/GST/DMZ and overbroad ranges.
  local kds_ranges
  mapfile -t kds_ranges < <(yq -r '.http.middlewares["kds-media-only"].ipAllowList.sourceRange[]?' "${file}")
  if [[ ${#kds_ranges[@]} -eq 0 ]]; then
    echo "traefik-dynamic.yml: middleware kds-media-only must define ipAllowList.sourceRange" >&2
    failed=1
  else
    local cidr
    for cidr in "${kds_ranges[@]}"; do
      case "${cidr}" in
        10.77.50.*|10.77.60.*|10.77.99.*|100.0.0.0/8|0.0.0.0/0|::/0)
          echo "traefik-dynamic.yml: kds-media-only must not admit '${cidr}'; restrict to MGMT, DFLT, Tailscale (100.64.0.0/10), and Docker proxy" >&2
          failed=1
          ;;
      esac
    done
  fi

  # Every file-provider router (e.g. truenas) must enable TLS and restrict
  # access with mgmt-and-tailnet-only.
  local routers router
  mapfile -t routers < <(yq -r '.http.routers | keys | .[]?' "${file}")
  for router in "${routers[@]}"; do
    export TRAEFIK_ROUTER=${router}
    if ! yq -e '.http.routers[strenv(TRAEFIK_ROUTER)] | has("tls")' "${file}" >/dev/null 2>&1; then
      echo "traefik-dynamic.yml: router '${router}' must enable tls" >&2
      failed=1
    fi
    if ! yq -e '.http.routers[strenv(TRAEFIK_ROUTER)].middlewares // [] | any_c(. == "mgmt-and-tailnet-only")' "${file}" >/dev/null 2>&1; then
      echo "traefik-dynamic.yml: router '${router}' must include mgmt-and-tailnet-only in middlewares" >&2
      failed=1
    fi
  done

  return "${failed}"
}

check_compose_routers() {
  local compose_file=$1
  local stack=$2
  local failed=0

  local services service
  mapfile -t services < <(yq -r 'explode(.) | .services | keys | .[]?' "${compose_file}")
  for service in "${services[@]}"; do
    export TRAEFIK_SERVICE=${service}
    local label_lines=()
    mapfile -t label_lines < <(
      yq -r '
        explode(.) | .services[strenv(TRAEFIK_SERVICE)].labels // []
        | ((select(tag == "!!map") | to_entries | .[] | .key + "=" + (.value | to_string)), (select(tag == "!!seq") | .[]))
      ' "${compose_file}"
    )

    local enabled=0
    declare -A router_seen=()
    declare -A router_tls=()
    declare -A router_mw=()

    local entry key val router_name
    for entry in "${label_lines[@]}"; do
      key=${entry%%=*}
      val=${entry#*=}
      if [[ ${key} == "traefik.enable" && ${val} == "true" ]]; then
        enabled=1
      elif [[ ${key} =~ ^traefik\.http\.routers\.([^.]+)\.rule$ ]]; then
        router_seen[${BASH_REMATCH[1]}]=1
      elif [[ ${key} =~ ^traefik\.http\.routers\.([^.]+)\.tls$ ]]; then
        router_tls[${BASH_REMATCH[1]}]=${val}
      elif [[ ${key} =~ ^traefik\.http\.routers\.([^.]+)\.middlewares$ ]]; then
        router_mw[${BASH_REMATCH[1]}]=${val}
      fi
    done

    if [[ ${enabled} -eq 1 && ${#router_seen[@]} -eq 0 ]]; then
      echo "${stack}/${service}: sets traefik.enable=true without declaring any traefik.http.routers.<name>.rule" >&2
      failed=1
    fi

    for router_name in "${!router_seen[@]}"; do
      if [[ ${router_tls[${router_name}]:-} != "true" ]]; then
        echo "${stack}/${service}: router '${router_name}' must set traefik.http.routers.${router_name}.tls=true" >&2
        failed=1
      fi

      # Only the explicitly allowed KDS media routers may omit kds-media-only@file.
      case "${router_name}" in
        plex|jellyfin) continue ;;
      esac

      local mw_csv=${router_mw[${router_name}]:-}
      local has_access_mw=0
      local mw
      IFS=',' read -r -a mw_list <<< "${mw_csv}"
      for mw in "${mw_list[@]}"; do
        mw=${mw//[[:space:]]/}
        if [[ ${mw} == "kds-media-only@file" || ${mw} == "mgmt-and-tailnet-only@file" ]]; then
          has_access_mw=1
          break
        fi
      done
      if [[ ${has_access_mw} -eq 0 ]]; then
        echo "${stack}/${service}: non-media router '${router_name}' must include kds-media-only@file or mgmt-and-tailnet-only@file in traefik.http.routers.${router_name}.middlewares" >&2
        failed=1
      fi
    done

    unset router_seen router_tls router_mw
  done

  return "${failed}"
}

check_repo() {
  local root=$1
  local failed=0

  if ! check_static_config "${root}/docker/init/traefik.yml"; then
    failed=1
  fi
  if ! check_dynamic_config "${root}/docker/init/traefik-dynamic.yml"; then
    failed=1
  fi

  local compose_file stack
  while IFS= read -r compose_file; do
    stack=$(basename "$(dirname "${compose_file}")")
    if ! check_compose_routers "${compose_file}" "${stack}"; then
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
    local name=$1 expected=$2 fn=$3
    shift 3
    if "${fn}" "$@" >"${tmp_dir}/${name}.out" 2>&1; then
      echo "ERROR: expected fixture '${name}' to fail" >&2
      failed=1
    elif ! grep -q -- "${expected}" "${tmp_dir}/${name}.out"; then
      echo "ERROR: fixture '${name}' failed without '${expected}':" >&2
      cat "${tmp_dir}/${name}.out" >&2
      failed=1
    fi
  }

  cat >"${tmp_dir}/static-insecure.yml" <<'YAML'
api:
  dashboard: true
serversTransport:
  insecureSkipVerify: true
providers:
  docker:
    endpoint: "tcp://docker-socket-proxy:2375"
    exposedByDefault: false
YAML
  expect_fail static-insecure 'global serversTransport.insecureSkipVerify must not be true' \
    check_static_config "${tmp_dir}/static-insecure.yml"

  cat >"${tmp_dir}/static-debug.yml" <<'YAML'
api:
  dashboard: true
  debug: true
providers:
  docker:
    endpoint: "tcp://docker-socket-proxy:2375"
    exposedByDefault: false
YAML
  expect_fail static-debug 'api.debug must not be true' \
    check_static_config "${tmp_dir}/static-debug.yml"

  cat >"${tmp_dir}/static-raw-socket.yml" <<'YAML'
providers:
  docker:
    endpoint: "unix:///var/run/docker.sock"
    exposedByDefault: false
YAML
  expect_fail static-raw-socket 'must target docker-socket-proxy' \
    check_static_config "${tmp_dir}/static-raw-socket.yml"

  cat >"${tmp_dir}/dynamic-broad-tailnet.yml" <<'YAML'
http:
  routers:
    truenas:
      middlewares:
        - mgmt-and-tailnet-only
      tls: {}
  middlewares:
    mgmt-and-tailnet-only:
      ipAllowList:
        sourceRange:
          - "10.77.1.0/24"
          - "100.64.0.0/10"
    kds-media-only:
      ipAllowList:
        sourceRange:
          - "10.77.1.0/24"
YAML
  expect_fail dynamic-broad-tailnet "sourceRange '100.64.0.0/10' is too broad" \
    check_dynamic_config "${tmp_dir}/dynamic-broad-tailnet.yml"

  cat >"${tmp_dir}/dynamic-truenas-kds-mw.yml" <<'YAML'
http:
  routers:
    truenas:
      middlewares:
        - kds-media-only
      tls: {}
  middlewares:
    mgmt-and-tailnet-only:
      ipAllowList:
        sourceRange:
          - "10.77.1.0/24"
          - "100.68.73.108/32"
    kds-media-only:
      ipAllowList:
        sourceRange:
          - "10.77.1.0/24"
YAML
  expect_fail dynamic-truenas-kds-mw "router 'truenas' must include mgmt-and-tailnet-only" \
    check_dynamic_config "${tmp_dir}/dynamic-truenas-kds-mw.yml"

  cat >"${tmp_dir}/compose-missing-mw.yml" <<'YAML'
services:
  radarr:
    labels:
      - traefik.enable=true
      - traefik.http.routers.radarr.rule=Host(`radarr.local.elmurphy.com`)
      - traefik.http.routers.radarr.tls=true
YAML
  expect_fail compose-missing-mw "non-media router 'radarr' must include kds-media-only@file" \
    check_compose_routers "${tmp_dir}/compose-missing-mw.yml" arrs

  cat >"${tmp_dir}/compose-missing-tls.yml" <<'YAML'
services:
  radarr:
    labels:
      - traefik.enable=true
      - traefik.http.routers.radarr.rule=Host(`radarr.local.elmurphy.com`)
      - traefik.http.routers.radarr.middlewares=kds-media-only@file
YAML
  expect_fail compose-missing-tls "router 'radarr' must set traefik.http.routers.radarr.tls=true" \
    check_compose_routers "${tmp_dir}/compose-missing-tls.yml" arrs
fi

if [[ ${failed} -ne 0 ]]; then
  exit 1
fi
echo "Traefik static, dynamic, and Compose router policy checks passed."
