# RouterOS role

This role configures the RouterOS 7 router through the API with
`community.routeros.api_modify`. Its data lives in `group_vars/routeros.yaml`
and `network/inventory.yaml`.

The role marks most entries that it creates with a `managed: routeros role`
comment. The comment doesn't mean that other entries are safe. For example, the
role also does the following:

- Takes the out-of-band (OOB) port and the DMZ port out of the bridge.
- Changes VLAN filtering and port settings on the bridge, and the existing MGMT
  DHCP server.
- Restricts the built-in management services, and turns off the insecure ones.
- Turns off IPv6.
- Removes unlisted members from the `MGMT` interface list.
- Removes its own old entries, such as firewall rules and DNS records, when
  they're no longer in the configuration.

## Prepare the router

1. Create a restricted API user:

   ```routeros
   /user group add name=API_GROUP policy=api,read,write,policy,test,sensitive
   /user add name=API_USER group=API_GROUP password=API_PASSWORD
   ```

   Replace the following:

   - `API_GROUP`: a name for the restricted group
   - `API_USER`: a name for the account that Ansible uses
   - `API_PASSWORD`: a password for that account

1. From `ansible/`, put `routeros_api_user` and `routeros_api_password` in the
   vault:

   ```sh
   ansible-vault edit group_vars/secrets.yaml --vault-password-file .vaultpass
   ```

1. Check the interface names, bridge name, and addresses in
   `group_vars/routeros.yaml` against the router.
1. In a RouterOS terminal, check the following:

   - `/ip service print` shows that `api-ssl` is turned on. Ansible connects
     through this service, and the role doesn't turn it on for you.
   - `/system resource print` shows a RouterOS version that meets the minimums in
     `group_vars/routeros.yaml`. The role checks this only at the end of a run.

1. Connect the admin computer to MGMT. Ansible connects to `routeros_api_host`,
   which is the MGMT gateway by default. To confirm that Ansible can sign in, run
   the following command, which only reads the RouterOS version:

   ```sh
   ansible-playbook run.yaml --vault-password-file .vaultpass --limit routeros \
     --tags always
   ```

1. If the role has never configured this router, the OOB port isn't set up yet.
   Make sure that you have another way to recover the router, such as a backup
   that you can restore after a reset. Even with the strict settings turned off,
   this run limits router management to MGMT and OOB, and takes ports out of the
   bridge. From MGMT, run the role with the strict settings turned off:

   ```sh
   ansible-playbook run.yaml --vault-password-file .vaultpass --limit routeros \
     -e routeros_enable_vlan_filtering=false \
     -e routeros_enable_default_drop=false
   ```

1. Connect a computer that has this repository to the OOB port, `ether7`, and
   give it the address `10.66.0.2/30`. Confirm that you can sign in to the router
   at `10.66.0.1`, and that Ansible can sign in there too:

   ```sh
   ansible-playbook run.yaml --vault-password-file .vaultpass --limit routeros \
     --tags verify -e routeros_api_host=10.66.0.1
   ```

   The checks expect the strict settings. If you turned those settings off in the
   previous step, add the same two `-e` options.

Keep the OOB connection available while the role runs. If you lose MGMT access,
use the OOB port to get back in. Don't rely on Winbox by MAC address.

## Apply the strict configuration

> [!WARNING]
> The role limits router management to MGMT and OOB, and changes which ports are
> in the bridge. A mistake can lock you out. Before you run the role,
> [prepare the router](#prepare-the-router).

`routeros_enable_vlan_filtering` and `routeros_enable_default_drop` default to
`true`, so a plain run applies the production configuration:

```sh
cd ansible
ansible-playbook run.yaml --vault-password-file .vaultpass --limit routeros
```

The run ends with read-only checks. To run only those checks, add
`--tags verify`. To test the firewall rule derivation without the router, run
`ansible-playbook tests/routeros-firewall-policy.yaml`. To test the version
check, run `ansible-playbook tests/routeros-version.yaml`.

The strict configuration enforces these rules:

- Router management services answer only from MGMT and OOB. MAC Telnet, MAC
  Winbox, and neighbor discovery answer only on the `MGMT` interface list, which
  includes `ether4` and `ether8` so LLDP-MED PoE+ negotiation keeps running on
  the AP ports while routed VLANs and the DMZ stay out.
- Router input ends in a managed drop rule. MGMT and OOB can manage the
  router. Other internal subnets can send it only DHCP, DNS, and ICMP.
- The DMZ reaches the router only for DHCP, DNS, and ICMP. It can't reach
  internal subnets.
- UniFi `l2_isolation` isolates GST clients on the same AP only. To block
  hardware switching between `ether4` and `ether8`, a switch rule sends GST
  frames from AP ports to the CPU (`redirect-to-cpu: true`, because the
  RB5009's 88E6393X switch chip rejects `switch1-cpu` in `new-dst-ports`) and
  bridge filters drop AP-to-AP forwarding.
- Internal subnets reach each other on UDP 41641 so Tailscale peers connect
  directly.
- KDS DNS on port 53 goes to the filtering resolver in `network/inventory.yaml`.
  The router drops DNS over TLS and DNS over QUIC from KDS.
- Each name in `routeros_docker_app_names` resolves to docker-host's SRV address
  on the LAN. Add new Docker apps to that list. There is no wildcard, because
  RouterOS lets one win over a record for a single app. A name that isn't listed
  goes to public DNS.
  MGMT, DFLT, and KDS can reach it on TCP 443.
- Only MGMT can reach the Talos VM from another subnet, on TCP 6443 and 50000.
- IPv6 is turned off system-wide. Nothing on the network uses it through the
  router, and Tailscale connects over IPv4. RouterOS keeps an existing SLAAC
  configuration until the next reboot.

`ether6` is the untagged DFLT access port, not a MGMT fallback. After you
change it, connect a client and confirm a DFLT lease, internet access, the
app routes, and no access to MGMT.

## Recover the router

Connect to the OOB port as described in
[Prepare the router](#prepare-the-router). Then point Ansible at the OOB address,
and turn off both strict settings:

```sh
cd ansible
ansible-playbook run.yaml --vault-password-file .vaultpass --limit routeros \
  -e routeros_api_host=10.66.0.1 \
  -e routeros_enable_vlan_filtering=false \
  -e routeros_enable_default_drop=false
```

This command turns off VLAN filtering on the bridge and removes the default drop
rule for forwarded traffic. It doesn't put the OOB or DMZ port back in the bridge,
and only MGMT and OOB can still manage the router.

To verify this state, run the same command with `--tags verify`. If a check
fails, inspect `/interface bridge vlan print`, `/interface bridge port print`,
`/ip dhcp-server print`, and `/ip firewall filter print`.

## MGMT on VLAN 1

MGMT keeps its gateway address and DHCP server on the raw `bridge` interface,
reached untagged through the bridge PVID 1. Follow these rules:

- Don't add the bridge as a tagged member of VLAN 1. MGMT DHCP then fails for
  clients without a static lease.
- Don't create a separate `vlan1-mgmt` interface. It took over VLAN 1 and
  locked out management.

## Proxmox host cabling

- VMs without a VLAN tag land on MGMT.
- The Proxmox host must not hold an address on the DMZ bridge, `vmbr1`.
- Keep `vmbr1` untagged.
- A DMZ guest must use `vmbr1`. If it gets a MGMT lease, the DMZ port is still
  in the bridge or the cabling is wrong. Fix that before you turn on
  `default-drop`.

## Cluster gateways

Follow the staged gates in `docs/runbooks/gateways.md` before enabling
`routeros_enable_cluster_gateways`. The role puts its explicit gateway drops
before WAN egress even when the flag is off. With the flag on it installs the
source/interface/port permits ahead of those drops, then the five static host
routes via Talos. Neither the default-drop recovery flag nor enabling DNS
permits other sources to reach the gateway addresses.

KDS keeps its filtered resolver and does not use these records. When an app moves,
add its name to `routeros_gateway_apps` with its gateway address name from
`network/inventory.yaml`. Its gateway record then replaces its Docker record. Keep
the name in `routeros_docker_app_names` until its Compose file is removed, because
CI compares the two and the Docker record is the way back. Gateway records exist
only while the gateway flag is on. Records last 5 minutes, so clients follow a move quickly.
Run reconciliation with the flag off to remove the gateway records, routes and
permits and keep the explicit drops. Check for stale connection tracking and
unmanaged rules, routes or DNS records before opening or reopening access.
