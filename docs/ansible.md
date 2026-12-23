# Run Ansible

Ansible configures the hosts, the bootstrap stack, and the RouterOS router.

## Before you begin

Prepare for the host that you want to configure:

- To get Ansible and its lint tools, run `nix develop` from the repository root.
- Put the vault password in `ansible/.vaultpass`.
- Before you run the `unifi-controller` play, check that the host has
  [enough free memory](proxmox-host.md#memory) and that the nightly backup isn't
  running. Then start VM 111. Stop it after you finish changing the UniFi
  network.

## Run a play

Before you run the `routeros` play, follow
[Prepare the router](../ansible/roles/routeros/README.md#prepare-the-router). A
mistake can lock you out of the router.

1. From the repository root, install the required collections:

   ```sh
   cd ansible
   ansible-galaxy install -r requirements.yaml
   ```

1. Run the play for one host:

   ```sh
   ansible-playbook run.yaml --vault-password-file .vaultpass --limit HOST
   ```

   Replace `HOST` with `docker-host`, `unifi-controller`, or `routeros`.

## Edit the secrets

To edit the encrypted variables, run the following command from `ansible/`:

```sh
ansible-vault edit group_vars/secrets.yaml --vault-password-file .vaultpass
```

## Roles

The following table lists what each role configures:

| Role | Purpose |
| --- | --- |
| `common` | SSH hardening, users, journald, swap, and the cloud-init cache |
| `firewall` | UFW policy |
| `docker-host` | Docker, NFS mounts, published-port policy, and the bootstrap stack |
| `unifi` | UniFi OS Server and its resolver check |
| `routeros` | Router VLANs, DHCP, DNS, firewall, NAT, and the out-of-band (OOB) port |
