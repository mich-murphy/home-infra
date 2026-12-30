<h1>
<picture>
  <source media="(max-width: 1150px)" srcset="docs/images/header-narrow.svg">
  <img src="docs/images/header.svg" alt="Home infrastructure">
</picture>
</h1>

This repository defines a single-server Proxmox homelab as code: its virtual machines, network, and self-hosted apps. It's my own setup, so use it as a reference rather than a template.

## How it works

Apps are moving from Docker Compose on `docker-host` to a Talos Kubernetes cluster. [Issue #2190](https://github.com/mich-murphy/home-infra/issues/2190) shows where each app runs. On the cluster, OpenTofu creates the virtual machine and Flux deploys the apps from `kubernetes/`.

The following diagram shows which tool sets up everything outside the cluster:

<picture>
  <source media="(max-width: 1150px)" srcset="docs/images/deployment-narrow.svg">
  <img src="docs/images/deployment.svg" alt="From this repository, Terraform manages virtual machines and UniFi networks, Ansible configures the hosts and router, and Portainer deploys the apps.">
</picture>

**Figure 1.** Terraform manages the machines and networks, Ansible configures the hosts and router, and Portainer deploys the apps on `docker-host`.

Terraform and Ansible share the VLANs, subnets, and most addresses in `network/inventory.yaml`.

On the cluster, Cilium's Gateway API serves the apps' web pages. For details, see [Gateways and network policy](docs/runbooks/gateways.md). On `docker-host`, most apps have a web page behind Traefik. The following diagram shows the typical path of a request there:

<picture>
  <source media="(max-width: 1150px)" srcset="docs/images/request-narrow.svg">
  <img src="docs/images/request.svg" alt="A browser request goes to Traefik on the Docker host, and then to an app container.">
</picture>

**Figure 2.** Traefik handles HTTPS for the apps on `docker-host`.

Traefik gets its certificate from Let's Encrypt by using a Cloudflare DNS challenge. Some stacks also store files on TrueNAS over NFS.

## Get started

These steps assume a Proxmox host that's already set up. Before you begin, do the following:

- Install [Nix](https://nixos.org/) with flakes turned on.
- Create the Ubuntu template in [Proxmox cloud templates](docs/proxmox-templates.md).
- Set up [the credentials and variables that Terraform needs](docs/terraform.md#before-you-begin).
- Put the vault password in `ansible/.vaultpass`.

To set up the virtual machines and the Docker host, do the following:

1. To get Ansible, Terraform, and the validation tools, open the development shell:

   ```sh
   nix develop
   ```

1. Create the virtual machines. Terraform state holds secrets, so keep it readable only by you:

   ```sh
   (umask 077; cd terraform && terraform init && terraform apply)
   ```

1. Install or restore TrueNAS on its virtual machine, and then [export its shares](docs/truenas-storage.md).
1. Wait until `docker-host` finishes cloud-init and joins the tailnet. Check that `ssh ansible@docker-host` works and that the VM can reach the TrueNAS shares, and then configure it:

   ```sh
   cd ansible
   ansible-galaxy install -r requirements.yaml
   ansible-playbook run.yaml \
     --vault-password-file .vaultpass \
     --limit docker-host
   ```

To configure the other hosts, see [Run Ansible](docs/ansible.md).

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
| `ansible/` | Hosts, the `init` stack, and the MikroTik router |
| `docker/` | Compose stacks |
| `kubernetes/` | Everything Flux deploys to the cluster |
| `talos/` | Talos machine configuration |
| `tofu/talos/` | The cluster's virtual machine |
| `network/inventory.yaml` | VLAN IDs, subnets, and addresses |

## Learn more

- [Networks and VLANs](docs/network.md)
- [Services in each stack](docs/services.md)
- [Docker deployment](docs/docker-deployment.md)
- [Docker hardening policy](docs/docker-hardening.md)
- [TrueNAS storage](docs/truenas-storage.md)
- [Proxmox host](docs/proxmox-host.md)
- [Kubernetes migration design](docs/kubernetes-migration.md)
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
