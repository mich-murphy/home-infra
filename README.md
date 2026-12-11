# Home infrastructure

Infrastructure as code for a single-server Proxmox homelab.

## Architecture

```text
Proxmox VE
├── truenas (101, SRV) ─── NFS shares
├── docker-host (102, SRV, Ubuntu 24.04) ─── Compose stacks behind Traefik
└── unifi-controller (111, MGMT) ─── UniFi OS Server, stopped by default
```

The server has 32 GB of RAM, which limits VM sizing.
`terraform/main.tf` sets each VM's CPU, memory, and disk.

| Path | Contents |
| --- | --- |
| `terraform/` | Proxmox VMs |
| `terraform/network/` | UniFi networks, WLANs, and APs |
| `ansible/` | Hosts, the bootstrap stack, and the RouterOS router |
| `docker/` | Compose stacks |
| `network/inventory.yaml` | VLAN IDs, subnets, and addresses for both tools |

The Ansible `routeros` role configures the MikroTik router. See the
[RouterOS role guide](ansible/roles/routeros/README.md).

| Network | Purpose |
| --- | --- |
| MGMT | Wired management |
| SRV | TrueNAS and docker-host |
| DFLT | Main wireless clients |
| KDS | Kids' wireless clients with filtered DNS |
| GST | Guest wireless clients, isolated |
| DMZ | Reserved isolated physical network |
| OOB | Break-glass router access on `ether7` |

## Set up the tools

Install [Nix](https://nixos.org/) with flakes, then run `nix develop` to get
every tool that this repository uses.

## Run Terraform

Terraform state holds secrets. It stays local and Git ignores it. Run
Terraform with `umask 077`:

```sh
(umask 077; cd terraform && terraform init && terraform apply)
(umask 077; cd terraform/network && terraform init && terraform apply -parallelism=1)
```

- Set the pinned MAC addresses in the ignored root `.envrc` as
  `TF_VAR_truenas_macaddr` and `TF_VAR_docker_host_macaddr`.
- All three VMs use `prevent_destroy`.
- VM 111 has `on_boot = false` and `started = false`. This isn't drift.
- Start VM 111 before you run the `unifi` role or `terraform/network`, and stop
  it afterward.
- Before you change a guest's cloud-init settings, read
  [Proxmox cloud templates](docs/proxmox-templates.md).

## Run Ansible

```sh
cd ansible
ansible-galaxy install -r requirements.yaml
ansible-playbook run.yaml --vault-password-file .vaultpass --limit docker-host
ansible-playbook run.yaml --vault-password-file .vaultpass --limit unifi-controller
ansible-playbook run.yaml --vault-password-file .vaultpass --limit routeros
ansible-vault edit group_vars/secrets.yaml --vault-password-file .vaultpass
```

| Role | Purpose |
| --- | --- |
| `common` | SSH hardening, users, journald, swap, and the cloud-init cache |
| `firewall` | UFW policy |
| `docker-host` | Docker, NFS mounts, published-port policy, and the bootstrap stack |
| `unifi` | UniFi OS Server and its resolver check |
| `routeros` | Router VLANs, DHCP, DNS, firewall, NAT, and the OOB port |

## Rebuild the network

1. Apply the root Terraform configuration.
1. Start VM 111.
1. Run the `unifi-controller` play.
1. Apply `terraform/network`.
1. Run the `routeros` play.
1. Stop VM 111.

## Docker services

Traefik serves every app on the shared `proxy` network, with TLS
certificates from the Cloudflare DNS challenge. Ansible deploys the `init`
stack to `/srv/init`. Portainer deploys the stacks in
`docker/portainer-stacks.yaml`. See [Docker deployment](docs/docker-deployment.md).

| Stack | Services |
| --- | --- |
| `init` | Traefik, socket proxy, Portainer, Pocket ID |
| `arrs` | Radarr, Sonarr, Lidarr, Prowlarr |
| `recyclarr` | Recyclarr |
| `downloads` | qBittorrent, qbitwebui, SABnzbd |
| `plex` | Plex, Tautulli, Seerr |
| `jellyfin` | Jellyfin |
| `immich` | Immich server, Immich machine learning, PostgreSQL, Valkey |
| `nextcloud` | Nextcloud, cron, PostgreSQL, Redis, Collabora |
| `miniflux` | Miniflux, PostgreSQL |
| `couchdb` | CouchDB for Obsidian sync |
| `audiobookshelf` | Audiobookshelf |
| `wallabag` | Wallabag, MariaDB, Redis |
| `pinchflat` | Pinchflat |
| `beszel` | Beszel monitoring hub |

Pin images to SHA-256 digests, and follow the
[Docker hardening policy](docs/docker-hardening.md). Other guides:

- [Recyclarr](docs/recyclarr.md)
- [Media metadata](docs/media-metadata.md)
- [Nextcloud](docker/nextcloud/README.md)
- [TrueNAS storage](docs/truenas-storage.md)
- [Proxmox host](docs/proxmox-host.md)

## CI

Each workflow in `.github/workflows/` runs one check from `_quality-gate.yaml`
on pull requests that change its paths. Run the same hooks locally with `prek`.
