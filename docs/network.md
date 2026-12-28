# Networks and VLANs

`network/inventory.yaml` defines the VLAN IDs, subnets, and addresses.
Terraform and Ansible both read it.

The following table lists the networks:

| Network | Purpose |
| --- | --- |
| MGMT | Wired management |
| SRV | TrueNAS, `docker-host`, and the Kubernetes node |
| DFLT | Main wireless clients |
| KDS | Wireless clients with filtered DNS |
| GST | Guest wireless clients, isolated |
| DMZ | Reserved, isolated physical network |
| OOB | Break-glass router access on `ether7` |

The following table shows what each network can reach directly. SRV isn't listed
because it hosts the apps:

| Network | Internet | Apps on the cluster | Apps on `docker-host` | Router settings |
| --- | --- | --- | --- | --- |
| MGMT | Yes | All three gateways | All | Yes |
| DFLT | Yes | `home` and `media` gateways | All except Portainer, TrueNAS, and the Traefik dashboard | No |
| KDS | Yes, with filtered DNS | `media` gateway | Plex and Jellyfin | No |
| GST | Yes | None | None | No |
| DMZ | Yes | None | None | No |
| OOB | No | None | None | Yes |

For the gateway addresses and how to test them, see
[Gateways and network policy](runbooks/gateways.md).

The Ansible `routeros` role configures the MikroTik router. For its firewall
rules and recovery steps, see the
[RouterOS role guide](../ansible/roles/routeros/README.md).
