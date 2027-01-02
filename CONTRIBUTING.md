# Contributing

Merging into `main` changes the running cluster. Review the [deployment
order](kubernetes/clusters/home/), describe how to verify and roll back
the change, and call out any data migration, downtime or manual steps.
OpenTofu and Ansible changes require a separate operator action.

- [Checks and CI](#checks-and-ci)
- [Proxmox host](#proxmox-host) · [Cloud templates](#proxmox-cloud-templates) · [OpenTofu](#run-opentofu)
- [Ansible](#run-ansible) · [RouterOS](#routeros-role) · [TrueNAS](#truenas-storage)
- [Media metadata](#media-metadata) · [Recyclarr](#recyclarr)
- [Cluster installation, access and recovery](README.md#install-the-cluster)

## Change an app

1. Start in `kubernetes/apps/<name>/`. Use lower-case, hyphenated resource
   names. Keep the directory, Flux name and Helm release name aligned for
   new apps. Don't rename existing releases or claims for style: changing a
   [release name](https://github.com/fluxcd/helm-controller/blob/v1.7.3/docs/spec/v2/helmreleases.md#release-name)
   uninstalls the old release. The `arrs` Kustomization groups related apps.
1. Use the shared [app-template](kubernetes/infrastructure/controllers/platform/app-template.yaml)
   for supported workloads, or upstream charts for controllers. For a
   single writer with an existing claim, use `Recreate` to avoid overlapping
   writers. Reserve StatefulSets for stable pod identities or per-replica claims.
1. Pin images by digest. Prefer restricted Pod Security, non-root processes,
   a read-only root filesystem and explicit writable mounts. Disable token
   mounting, drop all capabilities and prevent privilege escalation. Plex and
   Nextcloud currently need baseline namespaces; review their root entrypoints
   and added capabilities separately.
1. Set CPU and memory requests from observed demand and memory limits from
   measured peaks. Include startup, backup, indexing and transcodes, not just
   idle use. Compare container working sets, CPU usage, throttling, OOMs,
   node pressure and latency over the same workload before and after.
   [CPU limits throttle; memory limits can kill a process](https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/).
1. Add [network policy and a route](README.md#add-an-app), declare the
   [backup and restore path](README.md#restore-app-data), and register the
   app in [Flux](kubernetes/clusters/home/apps/apps.yaml). Check the rendered
   workload, not just chart values.
1. Verify the applied revision, readiness, [routes](README.md#check-the-result),
   access and backup after merging. Reverting Git doesn't undo a schema migration.

### Updates requiring operator checks

- **Nextcloud:** its startup guard requires installed files, config and image
  versions to match. A version bump alone blocks the upstream upgrade.
  [Test a coordinated recovery set](README.md#test-the-nextcloud-set-in-isolation)
  and rehearse the migration before merging. Don't remove
  the restore guard to force a start.
- **Secrets:** a refresh doesn't update environment variables in running
  processes or change a database role's password. Coordinate the provider,
  database, client rollout and rollback before rotating.
- **qBittorrent:** before approving a version or digest update, check every
  private tracker's allowed clients. Keep the pin if any tracker disallows it.
- **Cluster tools:** match the CLI and ISO to the Talos installer, and Helm
  to [helm-controller's SDK](https://github.com/fluxcd/helm-controller/blob/v1.7.3/go.mod).
  Update both platform hashes in `flake.nix`. For OCI charts update the digest,
  not only the tag.

## Checks and CI

Ansible, Comments, Kubernetes and the OpenTofu checks run on every pull request
to `main`. The OpenTofu checks retain the `Terraform` workflow and `terraform`
job names until the branch ruleset is migrated. Require these job checks in the
ruleset. Do not add workflow path filters to required checks: a skipped workflow
leaves the check pending. Other workflows may still filter by path.

To run the local hooks on every file, install
[prek](https://prek.j178.dev/) 0.6.2 or later, and then run `prek run --all-files` from the
development shell. Without arguments, `prek` checks only staged files. The required
Comments job runs the same policy hooks with `prek run --all-files --group policy`.
They check tracked paths and comments, Ansible condition types, cloud-init
configuration and the fixtures in `config/ast-grep/tests/`.

To reproduce the Kubernetes job, run the following from the repository root:

```sh
nix shell .#shellcheck -c shellcheck tests/kubernetes.sh
nix shell .#kubernetes-tools -c bash tests/kubernetes.sh
```

This fetches charts and schemas but needs no cluster access. It generates a
temporary Talos config, builds Kustomize targets, renders Helm releases,
checks app containers and routes, and tests Prometheus alerts. Schema checks
skip CRD definitions, not instances. This cannot test upgrades, admission,
data restores, connectivity or the live tailnet policy.

Run the OpenTofu checks from the repository root in a clean checkout without
operational state or credentials:

```sh
nix shell .#opentofu --command bash -euo pipefail <<'SCRIPT'
tofu fmt -check -recursive tofu
for root in tofu/proxmox tofu/network tofu/talos; do
  tofu -chdir="$root" init -backend=false -input=false -lockfile=readonly
  tofu -chdir="$root" validate
  tofu -chdir="$root" test
done
SCRIPT
nix shell .#shellcheck -c shellcheck tofu/proxmox/scripts/*.sh
```

The mocked plans check the UniFi VM's resolver and the Talos app disk without
contacting Proxmox or 1Password. The UniFi network root has no mocked plan test:
[OpenTofu 1.11.14 does not support imports in mocked tests](https://github.com/opentofu/opentofu/blob/v1.11.14/internal/tofu/provider_for_test_framework.go#L190-L192).
Its declarative imports are still part of the configuration checked by `validate`.

## Proxmox host

No infrastructure code manages the Proxmox host. Apply these settings by hand,
and reapply them after a reinstall. OpenTofu manages the guests.

### Access

- SSH accepts public keys only.
- OpenTofu provisions the guests through its own dedicated account. The
  credentials are in 1Password.
- Generate the `en_AU.UTF-8` locale so that PVE tools don't print Perl locale
  warnings.

### Fan and power policy

Two oneshot units in `/etc/systemd/system` run at boot:

| Unit | Effect |
| --- | --- |
| `supermicro-fan-thresholds.service` | Sets the BMC lower critical threshold to 140 RPM on `CPU_FAN1/2` and `SYS_FAN1/2` |
| `cpu-thermal-policy.service` | Sets RAPL PL1 to 65 W and PL2 to 125 W, and sets the BMC fan mode to Standard |

To check them, run `systemctl --failed`, `ipmitool sdr type fan`, and
`ipmitool sel elist | tail`.

### Memory

This 32 GB host has the following allocations:

| Guest | RAM |
| --- | --- |
| truenas (101) | 8 GiB |
| talos-home (103) | 13 GiB |
| unifi-controller (111) | 3 GiB, stopped by default |
| Host ZFS ARC | 3 GiB maximum, `zfs_arc_max` in `/etc/modprobe.d/zfs.conf` |

Before you grow a guest or start VM 111, check the host's available memory.
Don't start VM 111 during the nightly backup.

The host has no disk swap. `zram-tools` provides about 4 GiB of zram swap:
`/etc/default/zramswap` sets `CORES=1`, `PERCENT=12`, `PRIORITY=100`, and
`ALGO=lz4`. Don't add a swap file on `rpool`, because ZFS-backed swap can
deadlock.

### Backups

The following table describes the backup job:

| Item | Value |
| --- | --- |
| Storage | `truenas-backups`, NFSv4.2 to `slow/backups/proxmox` |
| Job | `backup-truenas-daily` at 02:30, snapshot mode, zstd, `repeat-missed` |
| Excluded | Templates 9001 and 9003, and the app disk of VM 103 |
| Retention | `keep-daily=7,keep-weekly=4,keep-monthly=3` |

The job includes TrueNAS on purpose: its boot disk is on `rpool`.

PVE notifications are off. [Grafana](README.md#home-monitoring-alerts) raises an alert if the nightly backup
fails or is missed.

#### Backup network

The host reaches TrueNAS from its own SRV address, `10.77.20.10`, so backup
traffic doesn't cross the router. Two files set this up:

- `/etc/network/interfaces` defines `vmbr0v20` on `eno2.20` with
  `10.77.20.10/32` and a host route to `10.77.20.101`.
- `/etc/network/srv-nfs.nft` loads the `inet srv_nfs` table. It allows only
  NFS (TCP 2049), rpcbind (TCP and UDP 111), and ICMP echo to TrueNAS.

Before you run `ifreload -a`, preview it with `ifreload -a -s` and
`ifquery --check vmbr0v20`. Afterward, confirm that `fwpr101p0` is still on `vmbr0v20`.

## Proxmox cloud templates

### Build the Ubuntu template for UniFi

Run `tofu/proxmox/scripts/build-ubuntu-template.sh` as root on the Proxmox host.
It needs the `local` and `local-zfs` storage. Run it without variables to print
its usage.

- Set `IMAGE_URL` to a versioned image URL and `IMAGE_SHA256` to its published
  SHA-256. Don't use a moving `latest` or `current` URL.
- `VMID` defaults to 9003 and `NAME` to `ubuntu-server-24-04-clean`. Keep
  template 9001 too.
- `FIRST_BOOT_TIMEOUT` defaults to 900 seconds. Raise it only after you check
  the VM console and the cloud-init logs.

If the template already exists, the script does nothing. If a non-template VM
has the same VMID, the script stops without destroying it. Inspect the VM
before removing it.

### Guest DNS

If a guest's cloud-init nameserver or search domain is unset, Proxmox copies it
from the host's `/etc/resolv.conf`. Tailscale owns that file, so the guest gets
MagicDNS, which fails for public names on the guest's physical interface.

The UniFi VM sets both values from `local.guest_dns` in
`tofu/proxmox/main.tf`: the router, `10.77.1.1`, and `home.arpa`.
The cloud-init rule requires the shared DNS settings; the mocked plan
checks their values. To align older templates, run this on the Proxmox host:

```sh
qm set 9001 --nameserver 10.77.1.1 --searchdomain home.arpa
qm set 9003 --nameserver 10.77.1.1 --searchdomain home.arpa
```

### Change a running guest's cloud-init settings

A change to a VM's `initialization` block updates the VM in place. Because
`reboot_after_update = true`, the apply then reboots a running guest. VM 111
stays stopped and picks up the change at its next start.

The change also gives the guest a new instance ID. Without protection,
cloud-init then treats the next boot as a first boot. It can regenerate the SSH
host keys and rerun provisioning.

The `common` role prevents this. It writes `manual_cache_clean: true` to
`/etc/cloud/cloud.cfg.d/99-manual-cache-clean.cfg`, so cloud-init trusts its
cached instance. Before you apply an `initialization` change, make sure the
guest has that file. Start VM 111 before running these commands.

```sh
cd ansible
ansible-playbook run.yaml --vault-password-file .vaultpass \
  --limit unifi-controller --tags cloud-init,dns --check --diff
ansible-playbook run.yaml --vault-password-file .vaultpass \
  --limit unifi-controller --tags cloud-init,dns
```

After the apply, confirm the following:

- On the guest, `/var/lib/cloud/data/instance-id` and
  `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` are unchanged.
- On the Proxmox host, `qm config <vmid>` shows the new `nameserver` and
  `searchdomain`.

A trusted cache also keeps the network configuration from the first boot, so
new DNS or IP settings reach the guest only when you provision it again. If
the guest's Python minor version changes, cloud-init discards the cache anyway.

## Run OpenTofu

Management TLS verification is currently disabled for the Proxmox guest and
UniFi network roots and the RouterOS API configuration. Don't treat an
encrypted connection as proof of the peer's identity. Confirm the management
path before applying changes. Plan certificate trust for both normal management
and out-of-band recovery before enforcing it.

Use a separate local `terraform.tfstate` in each OpenTofu root: `tofu/proxmox`,
`tofu/network`, and `tofu/talos`. State holds secrets. Keep it off Git, use
`umask 077`, and [verify an encrypted backup](README.md#back-up-and-recover-state)
after each write.

### OpenTofu prerequisites

- To get OpenTofu, run `nix develop` from the repository root.
- Give the
  [1Password provider](https://search.opentofu.org/provider/1password/onepassword/v3.4.1)
  access to the vault that holds the Proxmox and UniFi credentials.
- Make sure that your computer can reach the Proxmox host. OpenTofu uses its
  Tailscale name, `proxmox`, by default. To use another address, set
  `TF_VAR_proxmox_host`.
- Export the pinned TrueNAS MAC address as `TF_VAR_truenas_macaddr`. To load
  it automatically, set it in the root `.envrc`, which Git ignores, and use direnv.
- If the lab already exists, restore and verify its state **before** planning.
  Never treat missing state as a new deployment. For pre-cutover state, follow
  [Migrate existing Terraform state](#migrate-existing-terraform-state) first.
- Before you change a guest's cloud-init settings, read
  [Proxmox cloud templates](#proxmox-cloud-templates).

### Migrate existing Terraform state

This is an operator-only cutover for two **local default-workspace** states.
The flake resolves OpenTofu [1.11.14](https://github.com/opentofu/opentofu/releases/tag/v1.11.14).
Its [migration guide](https://opentofu.org/docs/v1.11/intro/migration/migration-guide/)
explains the general process but does not explicitly confirm support for
[Terraform 1.15.3](https://github.com/hashicorp/terraform/releases/tag/v1.15.3).
The repository does not use Terraform 1.15-specific configuration features.
That and successful offline checks do not establish compatibility with the
actual snapshots or live providers. If you require explicit upstream support
for the exact versions, stop here. Do not change tool or provider versions
as part of the cutover.

| Previous root | New root | State owner |
| --- | --- | --- |
| `terraform/` | `tofu/proxmox/` | TrueNAS and UniFi OS Server VMs |
| `terraform/network/` | `tofu/network/` | UniFi Network |

1. Pause **all** state writers and keep them paused through cutover or rollback.
   Locate the authoritative current `terraform.tfstate` for each root; a fresh
   Git checkout doesn't contain it. Verify its source, writer version, lineage,
   serial, and checksum against the operator's records. Stop for missing,
   stale, ambiguous or unexpected state, a non-default workspace, a different
   backend, or any unexpected writer version. Verify separate encrypted
   backups and keep the originals untouched. `tofu/talos` already uses
   OpenTofu: do not move, merge or convert its state.
1. Check the state format before running OpenTofu. The
   [Terraform 1.15.3 serializer](https://github.com/hashicorp/terraform/blob/v1.15.3/internal/states/statefile/version4.go#L702-L719)
   stores per-instance resource identities that the
   [OpenTofu 1.11.14 serializer](https://github.com/opentofu/opentofu/blob/v1.11.14/internal/states/statefile/version4.go#L792-L807)
   doesn't represent. A successful read alone doesn't rule out data loss on a
   later write. For each snapshot, set `snapshot` to its verified private copy
   and require this read-only check to exit successfully. Otherwise, stop.

   ```sh
   jq -e '
     .version == 4 and .terraform_version == "1.15.3"
     and (.resources | length > 0)
     and all(.resources[];
       (.instances | type == "array") and all(.instances[];
         .identity == null and
         (.identity_schema_version == null or .identity_schema_version == 0)))
   ' "${snapshot:?}" >/dev/null
   ```

1. Use separate private checkouts for the last Terraform revision and the new
   OpenTofu revision. With `umask 077`, place only verified copies of the two
   snapshots in the matching old and new roots, mode `0600`. Verify each copy
   byte-for-byte. Don't copy `.terraform/`, old lock files, saved plans, or
   workspace metadata. Clear CLI argument, workspace and data-directory
   overrides that could select a different state or disable locking. Use the
   same provider versions, inputs and management endpoints for each pair;
   source the required credentials separately.
1. With Terraform **1.15.3** in the old checkout and OpenTofu **1.11.14** in the
   new checkout, initialize each root with `init -input=false -lockfile=readonly`.
   Compare each pair's `state list` output exactly and check it against the
   expected managed objects, including indexed instances. Check provider identities
   and locked versions. OpenTofu
   [translates legacy provider registry addresses in memory](https://github.com/opentofu/opentofu/blob/v1.11.14/internal/tofumigrate/tofumigrate.go)
   when the old host isn't explicitly required in configuration. Don't edit
   state or lock files, re-import objects, run `state replace-provider`, use
   `init -migrate-state`, or bypass state locking. Stop if translation, schema
   loading or provider checks fail.
1. Compare a `plan -input=false -refresh=false -detailed-exitcode` with each CLI
   on the corresponding copy, then repeat without `-refresh=false` to check
   live drift. Use `-parallelism=1` for UniFi Network. Both types of plans can
   contact providers and read secrets. Run in approved maintenance windows;
   keep VM 111 in its configured stopped state for the Proxmox checks, then
   start the controller for the UniFi checks as described below. Require a
   genuine no-change result (exit 0) with each CLI. Stop on any error, unexpected
   warning, import, move, drift or proposed change; reconcile separately before
   retrying. Recheck both snapshots against the originals after planning.
1. Have the operator approve the verified state mapping and the no-change
   results before switching operational checkouts. Reconfirm the authoritative
   lineage, serial and checksum have not changed. Restore the verified file to
   each new root as in [state recovery](README.md#back-up-and-recover-state).
   Do not overwrite an existing state, reuse a plan from the checks, or run an
   apply merely to rewrite the state. Retire the old writers before using the
   new roots for normal work.

Before any OpenTofu state write, roll back by returning to the old checkout
and the untouched authoritative state. After a write, do not resume Terraform
or restore an older snapshot over the newer one. Stop all writers, preserve
both snapshots and investigate state and infrastructure together before
choosing a recovery action.

### Apply the configuration

1. From the repository root, initialize and plan the VM changes:

   ```sh
   umask 077
   tofu -chdir=tofu/proxmox init -input=false -lockfile=readonly
   tofu -chdir=tofu/proxmox plan
   ```

   Review the plan before applying. If approved, run
   `tofu -chdir=tofu/proxmox apply` and confirm the plan again at the prompt.
1. Check that the host has [enough free memory](#memory) and that
   the nightly backup isn't running. Then start VM 111, the UniFi controller.
1. If the controller isn't installed yet, run the
   [`unifi-controller` play](#run-a-play).
1. If the controller is new, restore a backup before you continue. The network
   configuration imports existing networks, WLANs, and access points by ID. It
   also expects adopted access points, and the access point and client groups
   that `tofu/network/unifi.tf` names.
1. From the repository root, initialize and plan the UniFi network changes:

   ```sh
   umask 077
   tofu -chdir=tofu/network init -input=false -lockfile=readonly
   tofu -chdir=tofu/network plan -parallelism=1
   ```

   If approved, run `tofu -chdir=tofu/network apply -parallelism=1` and confirm
   the plan again at the prompt.
1. [Back up the changed state and export the controller](README.md#back-up-and-recover-state)
   and then stop VM 111.

### Virtual machines

VM 101 runs TrueNAS with the guest agent disabled. The provider can
[omit default settings from imported state](https://github.com/bpg/terraform-provider-proxmox/blob/v0.125.2/proxmoxtf/resource/vm/vm.go#L4514-L4521)
even when Proxmox reports them. Writing them back can
[require a reboot](https://github.com/bpg/terraform-provider-proxmox/blob/v0.125.2/proxmoxtf/resource/vm/vm.go#L6395-L6425).
OpenTofu leaves the block alone and checks that it is absent or disabled
with the expected defaults. Stop if this check fails. Don't interrupt NFS
to reconcile an agent setting.

VM 111 has `on_boot = false` and `started = false`. This isn't drift. Its
existing Proxmox description still says `Terraform`: leave that managed value
unchanged to avoid a VM update during the tool cutover.

OpenTofu manages the Talos VM separately; see [Install the cluster](README.md#install-the-cluster).
For the server itself, see [Proxmox host](#proxmox-host).

## Run Ansible

Ansible configures UniFi OS Server and the RouterOS router.

### Ansible prerequisites

Prepare for the host that you want to configure:

- To get Ansible and its lint tools, run `nix develop` from the repository root.
- Put the vault password in `ansible/.vaultpass`.
- Before you run the `unifi-controller` play, check that the host has
  [enough free memory](#memory) and that the nightly backup isn't
  running. Then start VM 111. Stop it after you finish changing the UniFi
  network.

### Run a play

The UniFi role installs the server only when `/usr/local/bin/uosserver` is
missing. Changing the [installer pin](ansible/roles/unifi/defaults/main.yaml)
doesn't upgrade an existing installation. Before upgrading, verify a stopped
VM backup and save a [controller export](README.md#back-up-and-recover-state).
Run the checksum-verified [Linux x64 installer](https://ui.com/download/software/unifi-os-server)
with `--non-interactive` in the maintenance window, then check `uosserver version`.

Network updates separately. In `sudo uosserver shell`, check
`uos application current-version unifi` and `uos application latest-versions unifi`.
Use `uos application install unifi --version VERSION --max-release-channel release`
with the exact release build. Verify both versions, AP connectivity and the
console after a cold start. Save a new backup before stopping VM 111.
When removing or narrowing UFW allows, check the live rules: the role
adds configured entries but doesn't purge former sources.

Before you run the `routeros` play, follow
[Prepare the router](#prepare-the-router). A
mistake can lock you out of the router.

1. Install the pinned collections. Ansible ignores copies bundled with Python
   so the linter and playbooks use the same modules.

   ```sh
   cd ansible
   ansible-galaxy collection install -r requirements.yaml
   ```

1. Run the play for one host:

   ```sh
   ansible-playbook run.yaml --vault-password-file .vaultpass --limit HOST
   ```

   Replace `HOST` with `unifi-controller` or `routeros`.

### Edit the secrets

To edit the encrypted variables, run the following command from `ansible/`:

```sh
ansible-vault edit group_vars/secrets.yaml --vault-password-file .vaultpass
```

## RouterOS role

This role configures the RouterOS 7 router through the API with
`community.routeros.api_modify`. Its data lives in `ansible/group_vars/routeros.yaml`
and `network/inventory.yaml`.

The **RouterOS firewall policy** is the ordered traffic rules and NAT the
router enforces in strict or recovery mode.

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

### Prepare the router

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
     `group_vars/routeros.yaml`. The role checks this before changing the router, including on tagged runs.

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

### Apply the strict configuration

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
- Each name in `routeros_gateway_apps` has an exact LAN DNS record when the
  gateway flag is enabled. There is no wildcard: RouterOS lets a wildcard win
  over a record for a single app. Unlisted names go to public DNS.
- Only MGMT can reach the Talos VM from another subnet, on TCP 6443 and 50000.
- IPv6 is turned off system-wide. Nothing on the network uses it through the
  router, and Tailscale connects over IPv4. RouterOS keeps an existing SLAAC
  configuration until the next reboot.

`ether6` is the untagged DFLT access port, not a MGMT fallback. After you
change it, connect a client and confirm a DFLT lease, internet access, the
app routes, and no access to MGMT.

### Recover the router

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

### MGMT on VLAN 1

MGMT keeps its gateway address and DHCP server on the raw `bridge` interface,
reached untagged through the bridge PVID 1. Follow these rules:

- Don't add the bridge as a tagged member of VLAN 1. MGMT DHCP then fails for
  clients without a static lease.
- Don't create a separate `vlan1-mgmt` interface. It took over VLAN 1 and
  locked out management.

### Proxmox host cabling

- VMs without a VLAN tag land on MGMT.
- The Proxmox host must not hold an address on the DMZ bridge, `vmbr1`.
- Keep `vmbr1` untagged.
- A DMZ guest must use `vmbr1`. If it gets a MGMT lease, the DMZ port is still
  in the bridge or the cabling is wrong. Fix that before you turn on
  `default-drop`.

### Cluster gateways

Follow the staged gates in [Gateways and network policy](README.md#gateways-and-network-policy) before enabling
`routeros_enable_cluster_gateways`. The role puts its explicit gateway drops
before WAN egress even when the flag is off. With the flag on it installs the
source/interface/port permits ahead of those drops, then the five static host
routes via Talos. Neither the default-drop recovery flag nor enabling DNS
permits other sources to reach the gateway addresses.

KDS keeps its filtered resolver and does not use these records. To add an app,
list its name in `routeros_gateway_apps` with the gateway address name from
`network/inventory.yaml`. Gateway records have a five-minute TTL.
Run reconciliation with the flag off to remove the gateway DNS records, routes and
permits, and the qBittorrent peer forwarding rules. The gateway address drops remain. Check for stale connection tracking and
unmanaged rules, routes or DNS records before opening or reopening access.

## TrueNAS storage

No infrastructure code manages TrueNAS. Make changes in the TrueNAS UI or API,
then update this page. It records the intended storage configuration for
TrueNAS 25.10.9 (Goldeye).

### Pool

| Item | Value |
| --- | --- |
| Pool | `slow` |
| Data vdev | Mirror, 2 × 10 TB HDD |
| Special vdev | Mirror, 2 × 960 GB Kingston DC600M SSD with power-loss protection |
| Scrub schedule | Sunday 01:00, 28-day threshold |
| SMART short tests | Saturday 01:00, weekly |
| SMART long tests | 06:00 on days 2 and 9 for HDDs; days 16 and 23 for SSDs |

TrueNAS 25.10 [migrated scheduled SMART tests to cron](https://www.truenas.com/docs/scale/25.10/gettingstarted/versionnotes/).
All five jobs were enabled after the upgrade.

The special vdev is pool-critical. If you lose both SSDs, you lose the pool.
Follow these rules:

- Identify a drive by serial number or WWN, not by its `/dev/sdX` letter.
  Letters can change after a reboot.
- Don't hot-unplug a special-vdev SSD.
- Keep `special_small_blocks` below the dataset's `recordsize`. If they're
  equal, every block goes to the SSDs and fills them.
- `special_small_blocks` is 64K except on `slow/photos`, where it is 512K.
  Changing the threshold does not move existing blocks.

### Datasets

| Dataset | `recordsize` | `sync` | Notes |
| --- | --- | --- | --- |
| `slow/media` | 1M | `disabled` | `refquota` 7T |
| `slow/media/music` | 1M | `standard` | Local override |
| `slow/media/audiobooks` | 1M | `standard` | Local override |
| `slow/photos` | 1M | `standard` | `refquota` 512G, Immich |
| `slow/nextcloud` | 128K | `standard` | `refquota` 512G, Nextcloud data, case-insensitive, NFSv4 ACLs |
| `slow/backups` | 1M | `standard` | Parent of `proxmox` |
| `slow/backups/proxmox` | 1M | `standard` | `refquota` 1.5T, Proxmox backup target |

All datasets use LZ4 and `atime=off`. All except `slow/nextcloud` use POSIX
ACLs. Keep `sync=standard` on `photos`, `nextcloud` and the Proxmox backup
export. Set it explicitly on music and audiobooks: inheriting from `slow/media`
would ignore requests for durable writes. You can verify both the value and
its source with `zfs get sync slow/media slow/media/music slow/media/audiobooks`.

`refquota` limits live data only, not snapshots. The total size of
`slow/backups/proxmox` can exceed 1.5T. Don't shorten retention to fix this.

### Shares

- NFS is v4 only, with `allow_nonroot=true` and two server threads.
- Every export uses `sec=sys,rw,root_squash,all_squash` and has an empty
  `networks` field.

| Export | Allowed host | Mapped UID/GID |
| --- | --- | --- |
| `media`, `media/music`, `media/audiobooks` | `10.77.20.20` (Kubernetes node) | 1215 |
| `photos` | `10.77.20.20` | 1210 |
| `nextcloud` | `10.77.20.20` | 1205 (`nextcloud` user) |
| `backups/proxmox` | `10.77.20.10` (Proxmox SRV address) | 1225 |

The SMB share on `slow/nextcloud` is off. Keep it off: direct SMB
writes bypass Nextcloud's file cache.

### Protection

- Daily ZFS snapshots of `photos`, `nextcloud`, `media/music`, and
  `media/audiobooks`, kept for 7 days.
- Daily recursive snapshots of `slow/backups` at 06:00, kept for 14 days.
- Daily encrypted cloud sync to a Backblaze B2 bucket, listed in the following table.
  TrueNAS encrypts the files before upload, so Backblaze can see their names but not
  their contents. The B2 key can't permanently delete files, and the bucket keeps
  replaced and deleted files for 30 days, or 14 days for VM backups. The key,
  password, and salt are in the 1Password item `backblaze-home-files`.
- Native email alerts use SMTP on port 587 with STARTTLS, at the WARNING
  level.

| Cloud sync | Starts | Uploads |
| --- | --- | --- |
| `nextcloud` | 01:00 | Everything |
| `photos` | 01:10 | Everything, including Immich's database dumps, except its thumbnails and converted videos |
| `media/audiobooks` | 01:20 | Everything |
| `media/music` | 01:30 | Everything |
| `backups/proxmox/dump` | 03:00 | VM backups made on days 1, 8, 15, 22, and 29, excluding retired VM 102 and UniFi (VM 111) |

No replication task exists, so B2 holds the only copies outside this pool. These
have no copy there:

- The rest of `slow/media`, which has no scheduled snapshots either.
- New UniFi VM backups. Don't rely on an older archive as a current controller backup.
- Immich's thumbnails and converted videos. Immich can recreate them after a restore.

#### Backblaze caps

Backblaze refuses requests with a `403` once a cap is reached. Storage has one cap, and
daily downloads and Class B transactions have their own. The daily ones
[reset at midnight GMT](https://www.backblaze.com/docs/cloud-storage-data-caps-and-alerts).
Before a large restore, raise both daily caps on the Caps & Alerts page.

- The storage cap was stopping uploads on 2026-12-17, and still was at midnight on
  2026-12-25. They succeeded once the cap was raised that day.
- On 2026-12-25, the download cap stopped a backup test shortly after a 1.7 GB restore.
  Restic has to read from B2 to make a backup, so this cap can stop backups too.

#### Restore tests

| Date | Data | Result |
| --- | --- | --- |
| 2026-12-25 | Encrypted `nextcloud` | Restored to a laptop with rclone, using only the 1Password item. All 1,138 files matched the live copy by SHA-256. File permissions weren't checked. |
| 2026-12-25 | One folder of encrypted `nextcloud` | Restored with the commands in the [recovery kit](README.md#recovery-kit). All 49 files matched the live copy by SHA-256. |
| 2026-12-27 | Immich's scheduled database dump, from the TrueNAS copy | Restored to a throwaway PostgreSQL on the cluster. All 359,916 rows in 88 tables matched the dump. The photos weren't part of this test. |
| 2026-12-27 | Immich's 26 December database dump, from Backblaze | Downloaded and decrypted with rclone. It matched the TrueNAS file by SHA-256. It wasn't loaded into a database. |
| 2027-01-01 | Encrypted `nextcloud` | Downloaded and decrypted with rclone. All 1,142 files matched the live copy by SHA-256. File permissions weren't checked. |
| 2027-01-01 | Encrypted `photos`, `media/music`, and `media/audiobooks` | Compared with TrueNAS using `rclone cryptcheck`, which checks contents without a full download. All 36,234, 12,761, and 893 files matched. This wasn't a restore. |
| 2027-01-01 | That day's backups of the TrueNAS, Kubernetes, and UniFi VMs, from Backblaze | Downloaded and decrypted with rclone. All three matched the originals by SHA-256, and the originals passed `vma verify`. No VM was built from them. |
| 2027-01-01 | Immich's 31 December database dump, from the TrueNAS copy | Loaded into a throwaway PostgreSQL on the cluster without errors. It had the same 88 tables as the live database. Immich wasn't run on it. |

## Media metadata

These settings live in the apps, not in Git. Keep these settings when recreating the libraries.

### Radarr and Sonarr

- Name folders with the provider ID: `{tmdb-…}` for movies and `{tvdb-…}` for
  series.
- Write Kodi (XBMC) / Emby NFO files with metadata on and images off.
- Add Connect notifications to Plex and Jellyfin with **Update Library** on for
  import, upgrade, rename, and delete. NFS doesn't send file change events, so
  these notifications trigger the rescans.

### Jellyfin

| Library | Path | Metadata |
| --- | --- | --- |
| Movies | `/data/media/movies` | NFO, then TheMovieDb and OMDb |
| TV | `/data/media/tv` | NFO, then TheTVDB, TheMovieDb, and OMDb |
| YouTube | `/data/media/youtube/shows` | NFO only |
| Music | `/data/music` | MusicBrainz and TheAudioDB |

Keep internet providers off for YouTube, or they match channels to unrelated
series. If episode titles are missing, refresh the series with
**Replace all metadata**.

Jellyfin mounts `/data/media` read-write so that clients can delete items.
Before you delete an item in Jellyfin, unmonitor it in Sonarr or Radarr, or it
downloads again. Keep `/data/music` read-only, and don't nest bind mounts
inside it.

### Plex

| Section | Agent | Notes |
| --- | --- | --- |
| Movies | Plex Movie | Reads `{tmdb-…}` from folder names |
| TV | Plex TV Series | Aired order |
| YouTube | Plex NFO Series | Hidden |
| Music | Plex Music | Hidden |

The YouTube section must use the NFO agent. If you change a section's agent, you
must delete the section and create it again.

### Replace a corrupt file

Radarr and Sonarr check only file headers on import. To replace a file that
fails to play:

1. Delete the file in Radarr or Sonarr.
1. In **History**, mark the grab as failed to block the release.
1. Search again, then play the new file through to the end.

## Recyclarr

Recyclarr syncs Radarr and Sonarr custom formats, quality profiles, and quality
definitions from `kubernetes/apps/recyclarr/config/recyclarr.yml`. Don't edit them
in the app UIs. Recyclarr 9 runs as a server in the `arrs` namespace and reaches
both apps by their Service names.

### What Recyclarr manages

- **Quality profiles** come from TRaSH Guides by `trash_id`: Radarr
  `WEB 1080p` and Sonarr `WEB-1080p`. `recyclarr.yml` lists only the overrides:
  - Dual Audio profiles merge `Bluray-1080p` into the 1080p cutoff group so
    Radarr and Sonarr compare custom format scores across Bluray and WEB.
  - Sonarr `WEB-1080p` keeps legacy `Bluray-1080p`, `HDTV-1080p`, and `720p`
    fallbacks so existing episodes aren't queued for re-download.
- **Scores**: `reset_unmatched_scores` is on for every managed profile. A
  score set in the UI for an unlisted format resets to 0 at the next sync.
- **Custom formats** come from the guide plus two local formats in
  `kubernetes/apps/recyclarr/config/`. `local-dual-audio-original-english-*`
  applies only to non-English profiles so English titles don't prefer foreign
  dubs.
- `delete_old_custom_formats` is `false` so zero-scored streaming-service
  formats keep printing naming tags such as `[AMZN]`.

### What stays manual

- Media naming. Syncing it would rename the whole library.
- Delay profiles, indexers, download clients, and root folders.
- Lidarr. Recyclarr supports only Radarr and Sonarr.

### Sync changes

Flux applies the files in `kubernetes/apps/recyclarr/config/` as a ConfigMap. After
an edit is applied, restart Recyclarr so that it reads the new files, then preview
the sync for both apps:

```sh
kubectl -n arrs delete pod -l app.kubernetes.io/instance=recyclarr
kubectl -n arrs rollout status deploy/recyclarr
kubectl -n arrs exec deploy/recyclarr -c app -- recyclarr sync --preview
```

`--preview` reads both APIs and changes nothing. Check each app's changes before
the next scheduled sync, which runs daily at 04:00.
