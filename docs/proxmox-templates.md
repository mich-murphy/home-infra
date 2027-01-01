# Proxmox cloud templates

## Build the Ubuntu template for UniFi

Run `terraform/scripts/build-ubuntu-template.sh` as root on the Proxmox host.
It needs the `local` and `local-zfs` storage. Run it without variables to print
its usage.

- Set `IMAGE_URL` to a versioned image URL and `IMAGE_SHA256` to its published
  SHA-256. Don't use a moving `latest` or `current` URL.
- `VMID` defaults to 9003 and `NAME` to `ubuntu-server-24-04-clean`. Keep
  template 9001 too.
- `FIRST_BOOT_TIMEOUT` defaults to 900 seconds. Raise it only after you check
  the VM console and the cloud-init logs.

If the template already exists, the script does nothing. If a non-template VM
has the same VMID, the script stops and prints the commands to inspect and
remove it. It never destroys a VM itself.

## Guest DNS

If a guest's cloud-init nameserver or search domain is unset, Proxmox copies it
from the host's `/etc/resolv.conf`. Tailscale owns that file, so the guest gets
MagicDNS, which fails for public names on the guest's physical interface.

The UniFi VM sets both values from `local.guest_dns` in
`terraform/main.tf`: the router, `10.77.1.1`, and `home.arpa`.
`tests/terraform-cloud-init.sh` fails any `initialization` block that lacks
them. To align templates built before this change, run the following on the
Proxmox host:

```sh
qm set 9001 --nameserver 10.77.1.1 --searchdomain home.arpa
qm set 9003 --nameserver 10.77.1.1 --searchdomain home.arpa
```

## Change a running guest's cloud-init settings

A change to a VM's `initialization` block updates the VM in place. Because
`reboot_after_update = true`, the apply then reboots a running guest. VM 111
stays stopped and picks up the change at its next start.

The change also gives the guest a new instance ID. Without protection,
cloud-init then treats the next boot as a first boot. It can regenerate the SSH
host keys and rerun provisioning.

The `common` role prevents this. It writes `manual_cache_clean: true` to
`/etc/cloud/cloud.cfg.d/99-manual-cache-clean.cfg`, so cloud-init trusts its
cached instance. Before you apply an `initialization` change, make sure the
guest has that file. Start VM 111 before running these commands.

```sh
cd ansible
ansible-playbook run.yaml --vault-password-file .vaultpass \
  --limit unifi-controller --tags cloud-init,dns --check --diff
ansible-playbook run.yaml --vault-password-file .vaultpass \
  --limit unifi-controller --tags cloud-init,dns
```

After the apply, confirm the following:

- On the guest, `/var/lib/cloud/data/instance-id` and
  `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` are unchanged.
- On the Proxmox host, `qm config <vmid>` shows the new `nameserver` and
  `searchdomain`.

A trusted cache also keeps the network configuration from the first boot, so
new DNS or IP settings reach the guest only when you provision it again. If
the guest's Python minor version changes, cloud-init discards the cache anyway.
