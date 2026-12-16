#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
LIMA_HOME=$(mktemp -d /tmp/storage.XXXXXXXX)
export LIMA_HOME
cleanup() {
  if [[ -d ${LIMA_HOME}/storage ]]; then
    limactl delete --force storage || return 1
  fi
  rm -rf -- "${LIMA_HOME}"
}
trap cleanup EXIT

limactl start --name=storage --plain --tty=false \
  --set '.ssh.loadDotSSHPubKeys = false | .ssh.forwardAgent = false' template:ubuntu-24.04

guest() {
  limactl shell --workdir / storage sudo -- "$@"
}

guest mkdir /opt/storage-lab
COPYFILE_DISABLE=1 tar --format=ustar -cf - \
  ansible/roles/docker-host/tasks/{install,storage,storage-state,startup}.yaml \
  ansible/roles/docker-host/files/{protect-nfs-underlay,reconcile-nfs}.py \
  ansible/roles/docker-host/defaults/main.yaml ansible/requirements.yaml \
  tests/storage/{provision.sh,play.yaml,lifecycle.py,callback_plugins/barrier.py} |
  guest tar -C /opt/storage-lab -xf -
guest bash /opt/storage-lab/tests/storage/provision.sh
guest timeout 15m /opt/storage-lab/venv/bin/python /opt/storage-lab/tests/storage/lifecycle.py "$@"
