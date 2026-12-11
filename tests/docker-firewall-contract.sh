#!/usr/bin/env bash
# Enforce that Compose published ports and pinned proxy-network IPs stay in sync
# with Ansible's DOCKER-USER and UFW allowlists in ansible/group_vars/docker.yaml.
set -euo pipefail

script_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
target_root=${script_root}
run_fixtures=1

if [[ ${1:-} == "--root" ]]; then
  if [[ -z ${2:-} ]]; then
    echo "Usage: tests/docker-firewall-contract.sh [--root DIR]" >&2
    exit 2
  fi
  target_root=$2
  run_fixtures=0
elif [[ $# -gt 0 ]]; then
  echo "Usage: tests/docker-firewall-contract.sh [--root DIR]" >&2
  exit 2
fi

for command in comm find sort yq; do
  if ! command -v "${command}" >/dev/null 2>&1; then
    echo "ERROR: required command not found: ${command}" >&2
    exit 2
  fi
done

tmp_dir=$(mktemp -d)
trap 'rm -rf -- "${tmp_dir}"' EXIT

collect_compose_ports() {
  local docker_dir=$1
  local compose_file stack service kind raw host_ip published proto rest host_part

  while IFS= read -r compose_file; do
    stack=$(basename "$(dirname "${compose_file}")")
    local services=()
    mapfile -t services < <(yq -r 'explode(.) | .services | keys | .[]?' "${compose_file}")
    for service in "${services[@]}"; do
      export CONTRACT_SERVICE=${service}
      while IFS=$'\t' read -r kind raw host_ip proto; do
        [[ -z ${kind} ]] && continue
        if [[ ${kind} == "short" ]]; then
          proto="tcp"
          rest=${raw}
          if [[ ${rest} == */* ]]; then
            proto=${rest##*/}
            rest=${rest%/*}
          fi
          # Strip container port from the right: [host_ip:]host_port:container_port
          host_part=${rest%:*}
          host_ip=""
          if [[ ${host_part} == *:* ]]; then
            host_ip=${host_part%:*}
            host_ip=${host_ip#[}
            host_ip=${host_ip%]}
            published=${host_part##*:}
          else
            published=${host_part}
          fi
          if [[ ${host_ip} == "127.0.0.1" || ${host_ip} == "::1" ]]; then
            continue
          fi
          printf '%s/%s\t%s/%s\n' "${published}" "${proto}" "${stack}" "${service}"
        elif [[ ${kind} == "long" ]]; then
          if [[ ${host_ip} == "127.0.0.1" || ${host_ip} == "::1" ]]; then
            continue
          fi
          printf '%s/%s\t%s/%s\n' "${raw}" "${proto:-tcp}" "${stack}" "${service}"
        fi
      done < <(
        yq -r '
          explode(.) | .services[strenv(CONTRACT_SERVICE)].ports // [] | .[] |
          (if tag == "!!str" or tag == "!!int" then
            "short\t" + (. | to_string) + "\t\t"
          else
            "long\t" + ((.published // "") | to_string) + "\t" + (.host_ip // "") + "\t" + (.protocol // "tcp")
          end)
        ' "${compose_file}"
      )
    done
  done < <(find "${docker_dir}" -mindepth 2 -maxdepth 2 -name compose.yml -print | sort)
}

collect_compose_proxy_ips() {
  local docker_dir=$1
  local compose_file
  while IFS= read -r compose_file; do
    yq -r '
      explode(.) | .services[]? |
      select(.networks | tag == "!!map") |
      .networks.proxy.ipv4_address | select(. != null)
    ' "${compose_file}"
  done < <(find "${docker_dir}" -mindepth 2 -maxdepth 2 -name compose.yml -print | sort)
}

check_contract() {
  local docker_dir=$1
  local group_vars=$2
  local work=$3
  local failed=0

  if [[ ! -r ${group_vars} ]]; then
    echo "ERROR: Ansible docker group_vars not found: ${group_vars}" >&2
    return 1
  fi

  collect_compose_ports "${docker_dir}" | sort -u >"${work}/compose-ports-annotated"
  cut -f1 "${work}/compose-ports-annotated" | sort -u >"${work}/compose-ports"

  {
    yq -r '.docker_published_ports[]? | (.port | to_string) + "/" + (.proto // "tcp")' "${group_vars}"
    yq -r '.docker_tailscale_fallback_ports[]? | (.port | to_string) + "/" + (.proto // "tcp")' "${group_vars}"
  } | sort -u >"${work}/ansible-ports"

  local missing_in_ansible stale_in_ansible port owner
  missing_in_ansible=$(comm -23 "${work}/compose-ports" "${work}/ansible-ports")
  stale_in_ansible=$(comm -13 "${work}/compose-ports" "${work}/ansible-ports")

  if [[ -n ${missing_in_ansible} ]]; then
    while IFS= read -r port; do
      owner=$(awk -F'\t' -v p="${port}" '$1 == p {print $2}' "${work}/compose-ports-annotated" | paste -sd ',' -)
      echo "${owner}: published port ${port} is not allowlisted in ansible/group_vars/docker.yaml (add to docker_published_ports or docker_tailscale_fallback_ports)" >&2
    done <<< "${missing_in_ansible}"
    failed=1
  fi

  if [[ -n ${stale_in_ansible} ]]; then
    while IFS= read -r port; do
      echo "ansible/group_vars/docker.yaml: allowlisted port ${port} is not published by any Compose service; remove stale DOCKER-USER entry" >&2
    done <<< "${stale_in_ansible}"
    failed=1
  fi

  # Any UFW rule in firewall_allow_ports whose source IP falls inside the
  # Docker proxy subnet (172.20.1.0/24) must be statically pinned in Compose.
  collect_compose_proxy_ips "${docker_dir}" | sort -u >"${work}/compose-proxy-ips"
  local allow_ip
  while IFS= read -r allow_ip; do
    [[ -z ${allow_ip} ]] && continue
    if [[ ${allow_ip} == 172.20.1.* ]]; then
      if ! grep -qxF -- "${allow_ip}" "${work}/compose-proxy-ips"; then
        echo "ansible/group_vars/docker.yaml: firewall_allow_ports source ${allow_ip} is in the Docker proxy subnet but no Compose service pins networks.proxy.ipv4_address: ${allow_ip}" >&2
        failed=1
      fi
    fi
  done < <(yq -r '.firewall_allow_ports[]?.from | select(. != null)' "${group_vars}")

  return "${failed}"
}

failed=0
mkdir -p "${tmp_dir}/live"
if ! check_contract "${target_root}/docker" "${target_root}/ansible/group_vars/docker.yaml" "${tmp_dir}/live"; then
  failed=1
fi

if [[ ${run_fixtures} -eq 1 ]]; then
  expect_fail() {
    local name=$1 expected=$2 compose_yml=$3 vars_yml=$4
    local dir=${tmp_dir}/${name}
    mkdir -p "${dir}/docker/app" "${dir}/work"
    printf '%s\n' "${compose_yml}" >"${dir}/docker/app/compose.yml"
    printf '%s\n' "${vars_yml}" >"${dir}/docker.yaml"
    if check_contract "${dir}/docker" "${dir}/docker.yaml" "${dir}/work" >"${dir}/out" 2>&1; then
      echo "ERROR: expected fixture '${name}' to fail" >&2
      failed=1
    elif ! grep -q -- "${expected}" "${dir}/out"; then
      echo "ERROR: fixture '${name}' failed without '${expected}':" >&2
      cat "${dir}/out" >&2
      failed=1
    fi
  }

  expect_fail unallowlisted-port 'published port 8000/tcp is not allowlisted' \
'services:
  portainer:
    ports:
      - 8000:8000
      - 9443:9443' \
'docker_published_ports:
  - {port: 9443, proto: tcp}'

  expect_fail stale-allowlist-port 'allowlisted port 8080/tcp is not published' \
'services:
  app:
    ports:
      - 9443:9443' \
'docker_published_ports:
  - {port: 9443, proto: tcp}
  - {port: 8080, proto: tcp}'

  expect_fail unpinned-proxy-ip 'no Compose service pins networks.proxy.ipv4_address: 172.20.1.250' \
'services:
  beszel:
    networks:
      - proxy' \
'firewall_allow_ports:
  - {port: "45876", proto: tcp, from: 172.20.1.250}
docker_published_ports: []'
fi

if [[ ${failed} -ne 0 ]]; then
  exit 1
fi
echo "Docker Compose and Ansible firewall contract checks passed."
