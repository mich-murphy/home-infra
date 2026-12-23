# Networks and VLANs

`network/inventory.yaml` defines the VLAN IDs, subnets, and addresses.
Terraform and Ansible both read it.

The following table lists the networks:

| Network | Purpose |
| --- | --- |
| MGMT | Wired management |
| SRV | TrueNAS and `docker-host` |
| DFLT | Main wireless clients |
| KDS | Wireless clients with filtered DNS |
| GST | Guest wireless clients, isolated |
| DMZ | Reserved, isolated physical network |
| OOB | Break-glass router access on `ether7` |

The following diagram shows which networks can reach the internet, the apps,
and the router settings. SRV isn't listed because it hosts the apps:

<picture>
  <source media="(max-width: 1150px)" srcset="images/network-reach-narrow.svg">
  <img src="images/network-reach.svg" alt="MGMT reaches the internet, the apps, and the router settings. DFLT reaches the internet and every app except TrueNAS. KDS reaches the internet through filtered DNS, and only the Plex and Jellyfin apps. GST and DMZ reach the internet, but not the apps or the router settings. OOB reaches only the router settings.">
</picture>

**Figure 1.** Only MGMT and OOB can manage the router. Guests can reach the
internet, but not the apps.

The Ansible `routeros` role configures the MikroTik router. For its firewall
rules and recovery steps, see the
[RouterOS role guide](../ansible/roles/routeros/README.md).
