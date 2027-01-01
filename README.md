<h1>
<picture>
  <source media="(max-width: 1150px)" srcset="docs/images/header-narrow.svg">
  <img src="docs/images/header.svg" alt="Home infrastructure">
</picture>
</h1>

This repository defines a single-server Proxmox homelab as code: its virtual machines, network, and self-hosted apps. It's my own setup, so use it as a reference rather than a template.

## How it works

Apps run on a Talos Kubernetes cluster. OpenTofu manages the Talos VM, and Flux deploys from `kubernetes/`. Terraform manages the TrueNAS and UniFi VMs and the UniFi network. Ansible configures UniFi OS Server and the MikroTik router. Terraform and Ansible share the VLANs, subnets, and addresses in `network/inventory.yaml`.

Cilium's Gateway API serves app traffic. The router and Tailscale control access to the gateway addresses. cert-manager obtains certificates from Let's Encrypt, and apps that need shared files mount TrueNAS exports over NFS. See [Gateways and network policy](docs/runbooks/gateways.md).

## Get started

These steps assume a Proxmox host that's already set up. Before you begin, do the following:

- Install [Nix](https://nixos.org/) with flakes turned on.
- Create the Ubuntu template in [Proxmox cloud templates](docs/proxmox-templates.md).
- Set up [the credentials and variables that Terraform needs](docs/terraform.md#before-you-begin).
- Put the vault password in `ansible/.vaultpass`.

To set up the virtual machines:

1. To get Ansible, Terraform, and the validation tools, open the development shell:

   ```sh
   nix develop
   ```

1. Create the virtual machines. Terraform state holds secrets, so keep it readable only by you:

   ```sh
   (umask 077; cd terraform && terraform init && terraform apply)
   ```

1. Install or restore TrueNAS on its virtual machine, and then [export its shares](docs/truenas-storage.md).
1. [Install the Talos cluster and Flux](docs/runbooks/install-cluster.md).

To configure the router and UniFi OS Server, see [Run Ansible](docs/ansible.md).

## Rebuild the network

The UniFi controller, VM 111, is stopped by default. Start it only while you change the network. These steps assume a working management network and an existing controller.

Before you begin, do the following:

- Check that the Proxmox host has [enough free memory](docs/proxmox-host.md#memory) for VM 111, and that the nightly backup isn't running.
- [Prepare the router](ansible/roles/routeros/README.md#prepare-the-router), and confirm that you can sign in through its out-of-band port. Otherwise, the `routeros` play can lock you out.

To rebuild the network, do the following:

1. [Apply the Terraform configuration](docs/terraform.md#apply-the-configuration). That procedure tells you when to start and stop VM 111.
1. [Apply the strict router configuration](ansible/roles/routeros/README.md#apply-the-strict-configuration).

## Repository layout

The following table shows where to find the main files:

| Path | Contents |
| --- | --- |
| `terraform/` | Proxmox virtual machines |
| `terraform/network/` | UniFi networks, WLANs, and access points |
| `ansible/` | UniFi OS Server and the MikroTik router |
| `kubernetes/` | Everything Flux deploys to the cluster |
| `talos/` | Talos machine configuration |
| `tofu/talos/` | The cluster's virtual machine |
| `network/inventory.yaml` | VLAN IDs, subnets, and addresses |

## Learn more

- [Networks and VLANs](docs/network.md)
- [Kubernetes services](docs/services.md)
- [TrueNAS storage](docs/truenas-storage.md)
- [Proxmox host](docs/proxmox-host.md)
- [Kubernetes architecture](docs/kubernetes-architecture/index.html)
- [Install the cluster](docs/runbooks/install-cluster.md)
- [Gateways and network policy](docs/runbooks/gateways.md)
- [Home monitoring alerts](docs/runbooks/monitoring.md)
- [Recovery kit](docs/runbooks/recovery-kit.md)
- [Restore app data](docs/runbooks/restore-apps.md)
- [Checks and CI](docs/checks.md)

## Get help

To ask a question or report a problem, [open an issue](https://github.com/mich-murphy/home-infra/issues).

## License

[MIT](LICENSE). The font in the diagrams uses the [SIL Open Font License](docs/images/LICENSE-Monaspace.txt).
