#!/usr/bin/env bash
set -euo pipefail

cd /opt/storage-lab
[[ $(hostname -s) == lima-storage && $(systemd-detect-virt --vm) != none ]]
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y --no-install-recommends busybox-static git nfs-kernel-server nfs-common python3-venv iptables
python3 -m venv venv
venv/bin/pip install 'ansible-core==2.21.1'
posix=$(venv/bin/python -c 'import yaml; print(next("git+{name},{version}".format(**c) for c in yaml.safe_load(open("ansible/requirements.yaml"))["collections"] if c["name"].endswith("/ansible.posix.git")))')
venv/bin/ansible-galaxy collection install "${posix}"
venv/bin/ansible-playbook -i localhost, tests/storage/play.yaml --tags install

mkdir -p /etc/exports.d /srv/{primary,other}/nextcloud-data /mnt/lab/nextcloud-data /mnt/control /under
chown 1234:1234 /srv/{primary,other}/nextcloud-data /mnt/lab/nextcloud-data
mount --bind /mnt/lab /under
mount --make-private /under
ip netns add control
ip link add server type veth peer name client netns control
ip address add 192.0.2.1/30 dev server
ip link set server up
ip -n control address add 192.0.2.2/30 dev client
ip -n control link set client up
ip -n control link set lo up
printf 'local\n' >/under/identity
printf 'primary\n' >/srv/primary/identity
printf 'other\n' >/srv/other/identity
printf '%s\n' '/srv/primary 127.0.0.1(rw,sync,no_subtree_check)' \
  '/srv/other 192.0.2.2(rw,sync,no_subtree_check)' >/etc/exports.d/lab.exports
systemctl restart nfs-server
nsenter --net=/run/netns/control mount -t nfs4 -o vers=4.2,hard 192.0.2.1:/srv/other /mnt/control
systemctl start docker
mkdir -p image/bin
cp /bin/busybox image/bin/
tar -C image -cf - bin | docker import - lab-consumer
uname -r
docker version --format '{{.Server.Version}}'
venv/bin/ansible-playbook --version
