# RouterOS role

The role configures the RouterOS 7 router through the API with
`community.routeros.api_modify`. Its data lives in `group_vars/routeros.yaml`
and `network/inventory.yaml`.

The role changes only entries with a `managed: routeros role` comment. Its only
removal takes the DMZ port, `routeros_dmz_port`, out of the bridge.

## Prepare the router

1. Create a restricted API user:

   ```routeros
   /user group add name=<api-group> policy=api,read,write,policy,test,sensitive
   /user add name=<api-user> group=<api-group> password=<secret>
   ```

1. Put `routeros_api_user` and `routeros_api_password` in the vault:

   ```sh
   ansible-vault edit group_vars/secrets.yaml --vault-password-file .vaultpass
   ```

1. Check the interface names, bridge name, and addresses in
   `group_vars/routeros.yaml` against the router.
1. Confirm that you can reach the router through the out-of-band (OOB) port,
   `ether7`. Connect as `10.66.0.2/30` and reach `10.66.0.1`. Under VLAN
   filtering, the OOB port is the only way back in: console access on untagged
   VLAN 1 and Winbox by MAC address both stop working.

## Apply the strict configuration

`routeros_enable_vlan_filtering` and `routeros_enable_default_drop` default to
`true`, so a plain run applies the production configuration:

```sh
cd ansible
ansible-playbook run.yaml --vault-password-file .vaultpass --limit routeros
```

Before you turn on the default-drop firewall rule, reserve a DHCP lease for
`routeros_admin_station`, this Mac on MGMT. Without a reserved lease, the
station can get a different address and lose management access, which
locks you out of the router.

The run ends with read-only checks. To run only those checks, add
`--tags verify`. To test the firewall rule derivation without the router, run
`ansible-playbook tests/routeros-firewall-policy.yaml`. To test the version
check, run `ansible-playbook tests/routeros-version.yaml`.

The strict configuration enforces these rules:

- Router management services answer only from MGMT and OOB. MAC Winbox, MAC
  ping, and neighbour discovery answer only on the `MGMT` interface list, which
  includes `ether4` and `ether8` so LLDP-MED PoE+ negotiation keeps running on
  the AP ports while routed VLANs and the DMZ stay out.
- Router input ends in a managed drop rule. Internal subnets may send only
  DHCP, DNS, and ICMP to the router.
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
  KDS DNS over TLS and DNS over QUIC are dropped.
- `*.local.elmurphy.com` resolves to docker-host's SRV address on the LAN.
  MGMT, DFLT, and KDS can reach it on TCP 443.
- IPv6 is turned off system-wide. Nothing on the network uses it through the
  router, and Tailscale connects over IPv4. RouterOS keeps an existing SLAAC
  configuration until the next reboot.

`ether6` is the untagged DFLT access port, not a MGMT fallback. After you
change it, connect a client and confirm a DFLT lease, internet access, the
app routes, and no access to MGMT.

## Recover the router

Start from verified OOB access. Turn off both strict settings:

```sh
ansible-playbook run.yaml --vault-password-file .vaultpass --limit routeros \
  -e routeros_enable_vlan_filtering=false \
  -e routeros_enable_default_drop=false
```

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
