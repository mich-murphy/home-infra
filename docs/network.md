# Networks and VLANs

`network/inventory.yaml` defines the VLAN IDs, subnets, and addresses.
Terraform and Ansible both read it.

The following table lists the networks:

| Network | Purpose |
| --- | --- |
| MGMT | Wired management |
| SRV | TrueNAS and the Kubernetes node |
| DFLT | Main wireless clients |
| KDS | Wireless clients with filtered DNS |
| GST | Guest wireless clients, isolated |
| DMZ | Reserved, isolated physical network |
| OOB | Break-glass router access on `ether7` |

The following table shows what each network can reach directly. SRV isn't listed
because it hosts the apps:

| Network | Internet | Cluster gateways reachable directly | Router settings |
| --- | --- | --- | --- |
| MGMT | Yes | `media` (LAN address), `admin` | Yes |
| DFLT | Yes | `media` (LAN address) | No |
| KDS | Yes, with filtered DNS | `media` (both addresses) | No |
| GST | Yes | None | No |
| DMZ | Yes | None | No |
| OOB | No | None | Yes |

For the gateway addresses and how to test them, see
[Gateways and network policy](runbooks/gateways.md).

The Ansible `routeros` role configures the MikroTik router. For its firewall
rules and recovery steps, see the
[RouterOS role guide](../ansible/roles/routeros/README.md).
