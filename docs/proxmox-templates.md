# Proxmox cloud templates

## Build the Ubuntu template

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

Every guest therefore sets both values from `local.guest_dns` in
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
cloud-init then treats the next boot as a first boot. It regenerates the SSH
host keys, recreates the user, upgrades every package, and runs `tailscale up`
again.

The `common` role prevents this. It writes `manual_cache_clean: true` to
`/etc/cloud/cloud.cfg.d/99-manual-cache-clean.cfg`, so cloud-init trusts its
cached instance. Before you apply an `initialization` change, make sure the
guest has that file:

```sh
cd ansible
ansible-playbook run.yaml --vault-password-file .vaultpass \
  --limit <host> --tags cloud-init --check --diff
ansible-playbook run.yaml --vault-password-file .vaultpass \
  --limit <host> --tags cloud-init
```

For VM 111, start it first and use `--limit unifi-controller --tags
cloud-init,dns`.

After the apply, confirm the following:

- On the guest, `/var/lib/cloud/data/instance-id` and
  `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` are unchanged.
- On the Proxmox host, `qm config <vmid>` shows the new `nameserver` and
  `searchdomain`.

A trusted cache also keeps the network configuration from the first boot, so
new DNS or IP settings reach the guest only when you provision it again. If
the guest's Python minor version changes, cloud-init discards the cache anyway.

### Provision a guest again

1. Put a fresh auth key in the 1Password `tailscale authkey` field.
1. Apply Terraform so that the snippet carries the new key.
1. On the guest, run `sudo cloud-init clean --logs --reboot`. Don't add
   `--machine-id`.
1. Replace the guest's host key in `known_hosts`.
1. Run the `common` role again.

## Tailscale auth keys

The vendor-data snippet carries the Tailscale auth key. Terraform renders it in
memory and uploads it as a root-only snippet in `/var/lib/vz/snippets`. The key
also stays in 1Password, the Terraform state, and the cloud-init drive.

Inside the guest, cloud-init caches the key under `/var/lib/cloud` and
`/run/cloud-init`. The `cloud-init` tasks run
`ansible/roles/common/files/redact-cloud-init-tailscale-keys`, which overwrites
each copy and fails the play if any key remains. Redaction doesn't revoke the
key.

`tests/terraform-cloud-init.sh` fails if any of the following is true:

- A local file resource exists.
- A snippet isn't uploaded from `source_raw` with a root-only `file_mode`.
- A VM refers to a snippet by anything other than its literal volume ID.
- A DMZ guest requests IPv6.
