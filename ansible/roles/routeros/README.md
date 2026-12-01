# routeros role

<!-- markdownlint-disable MD013 -->

Configures the RouterOS v7 router over the API using
`community.routeros.api_modify`. All data lives in `group_vars/routeros.yaml`.

The role reconciles managed entries and leaves unrelated WAN/base rules alone.
`tasks/firewall-policy.yaml` derives canonical ordered firewall and NAT intent;
both reconciliation and live verification consume that intent. Managed entries
carry a `managed: routeros role` comment. The DMZ de-bridge is
the only managed removal, because physical isolation requires `routeros_dmz_port`
to be absent from the production bridge.

## Prerequisites

1. A restricted API user on the router, in its own group, holding only the
   policies the role needs:

   ```routeros
   /user group add name=<api-group> policy=api,read,write,policy,test,sensitive
   /user add name=<api-user> group=<api-group> password=<secret>
   ```

   Put `routeros_api_user` / `routeros_api_password` in the vault with
   `ansible-vault edit group_vars/secrets.yaml --vault-password-file .vaultpass`.
2. Confirm the interface names, bridge name and management addresses in
   `group_vars/routeros.yaml` against the live router.
3. **Out-of-band access staged before any VLAN-filtering work.** The role pulls
   the OOB port out of the bridge and addresses it; `group_vars/routeros.yaml`
   defines both. Confirm you can reach the router over it before going further.
   This is the only fallback that survives vlan-filtering — under filtering,
   untagged-VLAN1 console access **and** Winbox-by-MAC both stop working
   (learned the hard way on 2026-06-03).

## Normal run (strict steady state)

Strict mode is the variable default, so a direct
`ansible-playbook run.yaml --vault-password-file .vaultpass --limit routeros`
converges to the production posture:

```sh
ansible-playbook run.yaml --vault-password-file .vaultpass --limit routeros
```

It maintains: the out-of-band port, VLAN interfaces + per-VLAN DHCP, DMZ physical
isolation, ordered firewall rules / NAT, and management services restricted to
`routeros_router_admin_sources` (MGMT + OOB subnets). DMZ input is limited to
DHCP, DNS, and ICMP; an explicit DMZ-to-router drop follows those allows. An
explicit DMZ-to-internal drop precedes the DMZ-to-WAN allow independently of the
optional final default drop.
Internal subnets may reach each other on UDP 41641 (Tailscale's direct path),
after the OOB, DMZ and GST isolation drops, so tailnet peers on different VLANs
behind the same WAN IP connect directly instead of through a DERP relay.
Router input ends in a managed `INPUT DROP`: only DHCP, DNS and ICMP from
internal subnets, the DMZ allows, and MGMT/OOB management reach the router.
Connection-state handling, fasttrack and WAN masquerade come from the defconf
rules; `tasks/baseline.yaml` fails the run if any of them is missing, disabled
or below the managed rules. MAC-Winbox, MAC ping and neighbour discovery answer
only on the `MGMT` interface-list (bridge, OOB and the AP ports for LLDP PoE).

KDS plain DNS (UDP/TCP 53, any destination) is dst-NATed to the filtering
resolver handed out by DHCP (`dns` in `network/inventory.yaml`), so the filter
can't be bypassed by asking the router or another resolver. DoT/DoQ are dropped.

`tasks/dns.yaml` answers `*.local.elmurphy.com` with docker-host's SRV address,
so LAN clients reach Traefik directly instead of through Tailscale; public DNS
keeps the tailnet address for clients away from home. MGMT, DFLT and KDS may
reach SRV:443. GST gets a public resolver from DHCP because it can't reach SRV.
It also keeps `vlan-filtering` and managed `default-drop` enabled. The live router
was verified in this state on 2026-06-06.

`ether6` is the wired access port for the DFLT network. It is untagged with
its VLAN as PVID and is not a MGMT
fallback. `ether7` remains the sole dedicated OOB recovery path. After changing
the live port, connect a disposable client to `ether6` and verify a DFLT DHCP
lease, internet access, the expected application routes, and inability to reach
the MGMT subnet before considering the operation complete.

The run ends with read-only verification. Test strict and recovery policy
derivation locally without contacting the router:

```sh
cd ansible
ansible-playbook tests/routeros-firewall-policy.yaml
```

To run only the live checks, use the role's `verify` tags:

```sh
ansible-playbook run.yaml --vault-password-file .vaultpass --limit routeros --tags verify
```

## Scaffold / Recovery Run

A scaffold/recovery run explicitly overrides both strict defaults to false.
Use it only for bootstrap or recovery work before strict mode is re-enabled:

```sh
ansible-playbook run.yaml --vault-password-file .vaultpass --limit routeros \
  -e routeros_enable_vlan_filtering=false \
  -e routeros_enable_default_drop=false
```

⚠️ A 2026-06-03 apply that enabled vlan-filtering with MGMT bound to the raw bridge
caused a full management lockout that needed a physical reset. Strict mode is now
validated, but any scaffold/recovery work should still start from verified OOB access
(prereq 3).

To verify a scaffold/non-strict state only, use the same playbook with
`--tags verify` and the two strict-mode overrides above.

Also inspect `/interface bridge vlan print`, `/interface bridge port print`,
`/ip dhcp-server print`, and `/ip firewall filter print` if a check fails.

## MGMT / VLAN 1 DHCP (why it stays on the raw bridge)

MGMT keeps its gateway IP and DHCP server on the **raw `bridge` interface**, reachable
on VLAN 1 via the bridge PVID (=1) untagged path. The bridge is **not** a tagged member
of VLAN 1 in `bridge.yaml` (untagged ports only).

Adding the bridge to VLAN 1's *tagged* list — the earlier design — is what broke
dynamic MGMT DHCP under vlan-filtering: the bridge then expected VLAN 1 tagged while the
raw-bridge IP/DHCP operate untagged, so untagged clients' DISCOVERs went unanswered.
That was the recurring AP / travel-router / docker-host "random" DHCP loss. Static-lease hosts
kept working (which masked it). A later attempt to fix it by moving MGMT onto a dedicated
`vlan1-mgmt` interface **caused the 2026-06-03 lockout** (creating that interface hijacks
VLAN 1 CPU delivery from the raw-bridge IP); that approach was abandoned for this one.

⚠️ This binding is unverified under live vlan-filtering. Before trusting it: enable
filtering from the OOB port and confirm a VLAN 1 client still pulls a DHCP lease.

## Proxmox host topology

The RouterOS port map assumes a specific cabling and bridge layout on the
Proxmox host; `group_vars/routeros.yaml` holds it. Two invariants matter: VMs
without an explicit VLAN tag land on native MGMT, and the Proxmox host must not
hold an IP on the DMZ bridge.

Keep `vmbr1` as an untagged bridge unless there is a deliberate need to trunk VLANs into
the DMZ. Allowing all VLAN IDs on the DMZ bridge makes the host side broader than the
RouterOS model, which treats `ether2` as a single untagged L3 DMZ interface.

## Service VLAN cutover checks

`docker-host` is a service workload and should not live on native MGMT. Terraform
tags its NIC with VLAN 20 and this role reserves its lease on `srv-dhcp`. After the
VM reconnects or reboots, verify the guest holds an SRV lease, then update any
external DNS records still pointing service names at its old MGMT address.

The physical DMZ and `vmbr1` remain reserved for isolated future workloads.
Any future DMZ guest must use that bridge. If it receives an
MGMT lease instead, the router's DMZ port is still bridged into MGMT or the cabling
is wrong; do not enable `default-drop` until that is corrected.
