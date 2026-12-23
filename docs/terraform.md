# Run Terraform

Terraform manages the virtual machines (VMs) in Proxmox VE and the networks in
UniFi. The following table shows what each configuration directory manages:

| Path | Manages |
| --- | --- |
| `terraform/` | Proxmox VMs |
| `terraform/network/` | UniFi networks, WLANs, and access points |

## Before you begin

- To get Terraform, run `nix develop` from the repository root.
- Give the
  [1Password Terraform provider](https://registry.terraform.io/providers/1Password/onepassword/latest/docs)
  access to the vault that holds the Proxmox and UniFi credentials.
- Make sure that your computer can reach the Proxmox host. Terraform uses its
  Tailscale name, `proxmox`, by default. To use another address, set
  `TF_VAR_proxmox_host`.
- If you're creating `docker-host`, put a valid Tailscale auth key in the
  1Password item that holds the Proxmox credentials.
- Export the pinned MAC addresses as `TF_VAR_truenas_macaddr` and
  `TF_VAR_docker_host_macaddr`. To load them automatically, set them in the root
  `.envrc`, which Git ignores, and use direnv.
- If the homelab already exists, keep its Terraform state. Without the state,
  Terraform tries to create everything again.
- Before you change a guest's cloud-init settings, read
  [Proxmox cloud templates](proxmox-templates.md).

## Apply the configuration

Terraform state holds secrets. It stays local, and Git ignores it. To keep it
readable only by you, run Terraform with `umask 077`.

1. Create or update the VMs:

   ```sh
   (umask 077; cd terraform && terraform init && terraform apply)
   ```

1. Check that the host has [enough free memory](proxmox-host.md#memory) and that
   the nightly backup isn't running. Then start VM 111, the UniFi controller.
1. If the controller isn't installed yet, run the
   [`unifi-controller` play](ansible.md#run-a-play).
1. If the controller is new, restore a backup before you continue. The network
   configuration imports existing networks, WLANs, and access points by ID. It
   also expects adopted access points, and the access point and client groups
   that `terraform/network/unifi.tf` names.
1. From the repository root, create or update the UniFi networks:

   ```sh
   (umask 077; cd terraform/network && terraform init && terraform apply -parallelism=1)
   ```

1. Stop VM 111.

## Virtual machines

The server has 32 GB of RAM, which limits the size of each VM. The following
table lists the VMs:

| VM | ID | Network | Purpose |
| --- | --- | --- | --- |
| `truenas` | 101 | SRV | NFS shares |
| `docker-host` | 102 | SRV | Compose stacks behind Traefik, on Ubuntu 24.04 |
| `unifi-controller` | 111 | MGMT | UniFi OS Server, stopped by default |

VM 111 has `on_boot = false` and `started = false`. This isn't drift.

For the server itself, see [Proxmox host](proxmox-host.md).
