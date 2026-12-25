# Kubernetes migration design

**Status:** work started on 2026-12-24, after you wrote: "if weve got the cluster design
locked in and the acceptance criteria and defnition of done confirmed then lets cook and
drive this work through to completion". The empty cluster is running, and every app is
still on Docker. See [Where things stand](#where-things-stand).

The goal is to run every app on a new Talos Linux cluster, built beside the
live Docker host. Docker stays live until you sign off, and is then removed.

This design replaces one line of an earlier plan that isn't published here: "Compose on one
Docker VM; no Kubernetes". The reason given there still holds. One physical
server gains no high availability from Kubernetes. What it can gain is
automatic reconciliation from Git, a rebuildable platform, and enforced
network policy. The pilot in phase 2 tests whether that's worth the cost.

## Where things stand

Last updated on 2026-12-25. Update this section whenever a step finishes.

| Part | State |
| --- | --- |
| Memory | TrueNAS and docker-host were cut to 8 GiB each on 24 December. |
| Cluster | VM 103, `talos-home`, was built from the [install runbook](runbooks/install-cluster.md) and came back after a restart. Flux runs it from `main`. |
| Storage, secrets, and app backups | Merged and running. The [storage trial](#app-storage-and-backups) passed on 25 December. |
| Certificates | A Let's Encrypt staging certificate was issued. A production one hasn't been tried. |
| Encrypted off-site files | Nextcloud files, photos, and audiobooks are uploaded. Music was at 17% on 25 December. Only the Nextcloud files have been [test-restored](truenas-storage.md#restore-tests). |
| Immich backup | The first automatic backup on version 4.0.1 ran on 25 December. The file is intact, and its 11,432 asset rows match the live database. That file hasn't been restored. |
| Recovery kit | [Written](runbooks/recovery-kit.md), but not printed. |
| Monitoring | Ready in draft [#2180][pr-2180]. Not on the cluster. |
| Gateways and router | Ready in draft [#2181][pr-2181], which is based on #2180. Nothing is applied. A dry run on the live router showed only the expected changes. |

Next, in this order:

1. Check that the music upload finished. Restore a sample of the photos, audiobooks, and
   music, and compare each with the live copy.
1. Merge #2180 and apply its Talos patches. Check that every metrics target is up, repeat the
   read-only Grafana test, and measure memory against C3.
1. Back up the router. Then follow the gateways runbook in #2181, which covers the merge, the
   router, and Talos. Check that all 24 Docker app names still resolve before turning the
   gateways on.
1. Prove C1–C6 with a throwaway app, and then start the 7 days.
1. Agree the pilot's limits with you, and then move Miniflux and Audiobookshelf.

When the build is finished, remove the temporary access that the AI agent was given for it.

Waiting for you:

- Decide [where Blackbox Exporter runs](#monitoring-and-ai-debugging), before the first app
  moves.
- Raise Backblaze's [daily download caps](truenas-storage.md#backblaze-caps). A 1.7 GB
  test restore used them up on 25 December, which also stopped app backups until the reset.
- Print the [recovery kit](runbooks/recovery-kit.md) and keep it outside the house.
- Say when the old PostgreSQL 14 copies and manual Immich dumps can be deleted. Nothing has
  been deleted so far.

## What the earlier attempts teach

| Attempt | What happened | Lesson |
| --- | --- | --- |
| Jun–Sep 2025 | Three control-plane VMs with Longhorn. Volumes failed with multi-attach errors, and the cluster was reset in July and September. | Don't simulate several servers on one. |
| Feb 2026 | One node. The Proxmox host hung within minutes of the first Flux deployment. Several VM settings changed in one commit, so no cause was isolated. | Change one thing at a time, and trust the hardware first. |
| May 2026 | MemTest86 found a faulty 32 GB DIMM after a host crash on 18 May. | The DIMM might explain the February hangs. That's unproven, but Flux ran in November without a host hang. |
| Jun–Aug 2026 | Manifests for all the apps, with a single switch that stopped Docker and started Talos. It never ran, because there wasn't enough RAM. | Get one app live before writing the rest. Never cut over everything at once. |
| Nov 2026 | A live 3 GiB VM beside production: 135 commits and 78,068 added lines in 3 days. It stopped with 669 MiB available where the next test needed 832 MiB. | Size the VM first. Keep evidence proportionate. |

These choices were sound and stay: one Talos node, Flux, Cilium,
External Secrets with 1Password, cert-manager, local disks for app state,
static NFS volumes for media, and image digests copied from Compose.

## Capacity

RAM decides whether both platforms can run together.

| Item | Measured |
| --- | --- |
| Host RAM | 31,834 MiB, in one of four slots |
| Host RAM available with TrueNAS and Docker running, 24 December | 5,867 MiB |
| Docker containers at idle, 24 December | About 4.3 GiB |
| Talos, Kubernetes, and Cilium with no apps, November | About 2.1 GiB working set |
| Host RAM available with all three VMs running, 25 December | 4,088 MiB |
| Cluster VM RAM available before monitoring, 25 December | 3,312 of 5,836 MiB |

The server has 32 GB, so Docker shrinks as apps leave and the cluster takes the
space. These targets, in GiB, are estimates to confirm at each step:

| Step | TrueNAS | Docker | Talos | Host and ARC | Spare |
| --- | --- | --- | --- | --- | --- |
| Before 24 December | 10 | 10 | 0 | 5 | 6 |
| Empty cluster (now) | 8 | 8 | 6 | 5 | 4 |
| Pilot | 8 | 8 | 7 | 5 | 3 |
| Downloads moved | 8 | 6 | 9 | 5 | 3 |
| Immich and Nextcloud moved | 8 | 4 | 11 | 5 | 3 |
| Docker removed | 8 | 0 | 15 | 5 | 3 |

Each Talos resize needs a reboot, because [Talos doesn't support memory
hotplug][talos-pve]. TrueNAS lists [8 GB as enough for basic use][truenas-ram]
with up to eight drives. The UniFi VM can't run beside both platforms.

From the pilot onward, the three VMs together get at most 23 GiB. By calculation, that
leaves the host about 2,795 MiB, and C3 needs 2,048 MiB. At 24 GiB it would keep only
about 1,771 MiB. These rules manage the risk that remains:

- Resize one VM at a time, and keep the change only if C3 holds through a night of
  backups.
- Move the downloads and the Immich and Nextcloud waves one app at a time, and
  resize between apps. The cluster has to hold an app before Docker can shrink.
- Limit heavy jobs, such as unpacking and photo processing, to one at a time.
- If C3 fails, stop. The choices are then fewer platform parts or more RAM.

Monitoring is the largest addition to the platform. With Loki included from the start,
it's estimated at 1.4–2.7 GiB. Phase 1 measures the real figure on the empty cluster,
before any app moves.

## Design

| Area | Choice | Why |
| --- | --- | --- |
| Topology | One Talos VM as control plane and worker | Three VMs would still fail together with the server. |
| Versions | Talos 1.15.x and Kubernetes 1.36.x | Talos 1.14 community support [ended on 23 December][talos-matrix]. Cilium 1.20 [lists Kubernetes only up to 1.36][cilium-k8s]. |
| VM | OVMF, q35, `host` CPU, VirtIO SCSI (not Single), no ballooning | [Talos guidance for Proxmox][talos-pve]. |
| Machine config | `talosctl` patches in Git, secrets in 1Password | No extra tool. talhelper is archived. |
| VM provisioning | OpenTofu, in a new root with its own state | The old root state is lost, so a new root can't touch the live VMs. |
| GitOps | Flux, with its install files in Git | Already known here, and fewer moving parts than Flux Operator. `flux bootstrap` isn't used, because it pushes to `main`, and an admin account can bypass the pull request rule. The repo is public, so Flux reads it without a key. The Flux MCP server needs the operator, so AI agents use the read-only `flux` CLI instead. |
| App packaging | bjw-s app-template, plain manifests for exceptions | June's hand-written manifests repeated the same six files per app. |
| Network | Cilium 1.20.x, replacing kube-proxy | One component for pod networking, policy, load balancing, and ingress. The single-node Talos bug that pinned the June design is [closed][cilium-46010]. |
| Service addresses | Cilium LB IPAM, with a fixed route on the MikroTik router for each address | With one node, the next hop never changes, so BGP would add a moving part for no gain. The addresses sit outside every existing subnet, so all traffic to them passes the router's firewall. Cilium BGP becomes the choice if a second node is added. L2 announcements are still [beta][cilium-l2]. |
| Ingress | Cilium Gateway API, with separate `admin`, `home`, and `media` gateways and addresses | Nothing extra to run. It served HTTP and HTTPS here in November and returned 404 for unknown hostnames. Envoy Gateway separates the gateways better, but by default it reserves 1.75 GiB. See [Network rules](#network-rules) for the trade-off. |
| Login | Native OIDC to Pocket ID where the app supports it. oauth2-proxy sits in front of apps with no login. | Admin pages need both an allowed network and a login. Cilium's own external auth is new in 1.20 and [experimental][gep-1494] in Gateway API. |
| Tailnet access | Tailscale operator running a subnet router pod that advertises only the gateways' Tailscale addresses. See [Home and away](#home-and-away). | Grants let friends reach only `media`. The operator was removed in February during the instability, so it's added last and tested alone. Proxmox stays on the tailnet for recovery. |
| App names | One record per app in public DNS, pointing at its gateway's Tailscale address, and one on the router, pointing at its home address | Separate records let apps move one at a time. On RouterOS a wildcard wins over an app's own record, so the router lists every Docker app by name instead. |
| Secrets | External Secrets with the 1Password SDK, read-only vault | Existing secrets keep working if 1Password is unreachable. |
| Media | Static NFS volumes, NFSv4, `hard` | Same behavior as today. |
| Databases | One plain PostgreSQL per app, with no operator | See [Databases](#databases). Apps on SQLite stay on SQLite. |
| GPU | Intel device plugin, shared by Plex, Jellyfin, and Immich | Only one VM can hold the iGPU, so it moves once. |
| Monitoring | kube-prometheus-stack, Loki, Alloy, and Blackbox Exporter | One set of tools for metrics, health checks, logs, alerts, and dashboards. See [Monitoring and AI debugging](#monitoring-and-ai-debugging). |
| File storage | Keep the TrueNAS VM | Storage keeps running when the cluster restarts or is rebuilt. See [Why TrueNAS stays separate](#why-truenas-stays-separate). |
| CI | Render every Flux resource, validate schemas, scan for secrets | The gate runs on every pull request. |

### Home and away

Traffic at home goes straight through the router, and Tailscale is used away from home.
The `admin` gateway is the exception:

| Gateway | At home | Away |
| --- | --- | --- |
| `home` | Direct, from the main Wi-Fi | Tailscale, for you and the people you share with |
| `media` | Direct, from the main and KDS Wi-Fi | Tailscale, friends included |
| `admin` | Tailscale, or directly from MGMT | Tailscale, your devices only |

- **Why `admin` differs:** the router sees only that a device is on the main Wi-Fi, not
  whose it is. Tailscale checks the device and its owner. MGMT keeps a way in if
  Tailscale is down.
- **`home` and `media` each have two addresses.** The Tailscale operator advertises only
  the second one. If it advertised the home address, a device at home with Tailscale on
  could take the slower route. Cilium's gateway accepts several addresses.
- **DNS picks the route.** The router answers with the home address, and public DNS with
  the Tailscale one. A device at home that skips the router's DNS still works, but over
  Tailscale.
- **KDS always gets the public answer**, because the router sends its DNS to a filtering
  resolver. The router therefore also routes the Tailscale address of `media`, for KDS
  only.

### Network rules

- **Doors are separated by address, not by app policy.** Cilium gives traffic from
  every gateway the same [`ingress` identity][cilium-ingress], so an app can't tell
  which gateway a request used. Three controls replace that: the router and Tailscale
  grants limit who reaches each address, app policies stop pods from reaching gateways
  they don't need, and each gateway accepts routes only from namespaces labelled for it.
- **Source ranges are only a second layer.** Cilium [ignores them for traffic from
  inside the cluster][cilium-kpr], which includes the Tailscale pod. By default they
  also don't cover node ports, so the gateways are published as `LoadBalancer` only.
- **The remaining risk is a mistake in Git.** An admin app with both the wrong namespace
  label and the wrong gateway would be reachable on `media`. CI rejects an app whose
  access class, label, and gateway don't match.
- **Tailscale never runs on the Talos host.** It sets a kernel option that
  [breaks Cilium's proxy][cilium-48706]. Several reports of the gateway failing to
  reach apps on its own node trace to that option.
- **The policy for the `ingress` identity lists no ports.** Listing them is the
  likely cause of one report where [every route returned 403][cilium-49297].
- **"Internet access" excludes home networks.** Cilium's `world` means every address
  outside the cluster, including the router and TrueNAS. Apps that need the internet
  get a rule that leaves out all private ranges.
- **qBittorrent's peer port has its own address**, separate from the three gateways.
  The router forwards only that port to it.
- **From outside the cluster, the Talos and Kubernetes APIs accept only MGMT**, which
  includes the Proxmox host. Talos's own firewall enforces this, because devices on the
  same VLAN bypass the router. Away from home, you connect through Proxmox, which works
  when the cluster doesn't. That firewall lets pods reach the Kubernetes API, because
  controllers need it, so app policies have to block it.
- **Per-gateway source ranges use an alpha Cilium resource.** Read its release notes
  before each Cilium upgrade, and upgrade one minor version at a time.

A comparison on 24 December rated Envoy Gateway moderately higher, because each of its
gateways has its own proxy that app policies can tell apart. You chose Cilium to save
memory. Envoy Gateway comes back only if Cilium fails a C5 test and has no supported
fix. Both use the standard Gateway API, so most routes would carry over.

### Databases

Immich, Nextcloud, and Miniflux each get their own PostgreSQL, kept in the app's own
folder:

| App | Image | Version |
| --- | --- | --- |
| Immich | [Immich's own][immich-pg-image], which includes the vector extensions it needs | 19, as today |
| Nextcloud | Official `postgres` | 18, as today |
| Miniflux | Official `postgres` | 19, as today |

- **Separate servers stay.** CloudNativePG's own docs [recommend one per app][cnpg-faq],
  and Nextcloud doesn't support the version Miniflux already uses. All three together
  use under 300 MiB, so sharing would save little.
- **CloudNativePG was dropped.** Its main strengths are failover, which needs a second
  server, and continuous archiving, which this design doesn't use. With one instance it
  also [blocks node drains][cnpg-drain] by default, which gets in the way of Talos
  upgrades. Immich [doesn't officially recommend][immich-pg] an external PostgreSQL.
- **What that costs:** major version upgrades are done by hand, using a dump and restore
  or Immich's upgrade image. Reconsider if a second server is added, or if losing up to a
  day of changes becomes unacceptable.
- **Immich was upgraded on Docker first**, on 24 December. PostgreSQL 14 had
  [lost support on 12 November][pg-versions]. The database is now on 19, and all 85 tables
  kept their row counts. Immich moved from 3.4.3 to 4.0.1 the same day, because 3.4.3
  can't back up PostgreSQL 19.
- **Immich keeps its original search models**, through
  `MACHINE_LEARNING_MODEL_REVISION=main`. The setting has to move to Kubernetes with it.
  Version 4's default models would make new photos less comparable with the stored search
  data, unless every photo is reprocessed.

### Monitoring and AI debugging

| Part | Role | When |
| --- | --- | --- |
| Prometheus and Grafana | Metrics and dashboards, 7 days kept, 60-second interval | Phase 1 |
| Blackbox Exporter | Checks each app's page content, its certificate, and DNS. Where it runs is undecided; see below. | Before the first app moves |
| Exporters for Proxmox, TrueNAS, and the router | Disk health, pool state, and host memory | Phase 2 |
| Loki and Alloy | Logs and Kubernetes events, 7 days kept to match the metrics. Alloy collects them, Loki stores them, and Grafana shows them beside the metrics. | Phase 1 |

Alert rules run in Prometheus and show in Grafana. Nothing sends them to you, so you see
a problem only when you open Grafana, and a dead server shows nothing at all. You chose
this on 25 December: "loki/prometheus/grafana only".

Loki runs as a single process on a local volume. The Docker containers wrote about
0.36 MB of logs in one quiet hour on 24 December, or roughly 9 MB a day at that rate, so
one process is plenty. The [Loki chart][loki-chart] turns on two memory caches by
default, sized at 8 GB and 1 GB. Both are turned off, along with its canary and
gateway. Alloy reads logs through the Kubernetes API, so it needs
[no privileged access][alloy-logs].

Tempo is left out, because nothing here produces traces. Talos doesn't expose etcd,
scheduler, or controller metrics by default, so the machine config turns them on for
Prometheus only. Alerts for kube-proxy and multi-node setups are turned off.

**Decision needed: where Blackbox Exporter runs.** The plan was the Proxmox host. A test on
25 December showed that a pod can't connect to either of Proxmox's addresses. The host's own
firewall limits 10.77.20.10 to TrueNAS file sharing, and requests to 10.77.1.100 never
arrive. The management network also can't open the `home` and `media` gateways.

- **Proxmox host:** needs an opening in the host firewall, a reply route, and router rules
  for the two gateways. It tests the same path your devices use.
- **Inside the cluster:** needs no Proxmox or router change. It needs an exception to the
  rule that blocks pods from the gateways, and it doesn't test the router.

An AI agent on your laptop gets the same evidence you do, and can't change
anything. The setup and test results are in the monitoring runbook, which arrives with
[#2180][pr-2180]:

- The official Grafana MCP server, with write tools off and a Viewer account.
- A Kubernetes account that can't read Secrets, run commands in pods, or edit.
- The Talos `os:reader` role, and Cilium's Hubble for blocked connections.
- Every alert links to its runbook in `docs/`, and each Flux deployment is marked on
  the dashboards.

These limits hold only if the agent can't use your administrator credentials, so those
stay in 1Password and need your approval each time. Logs can still contain a leaked
password, or text written by outsiders. Agents must treat logs as data, never as
instructions. Nothing AI-related runs in the cluster.

### Why TrueNAS stays separate

TrueNAS is an operating system, so it can't run as an app in Kubernetes. Folding it
in would mean another system taking over its disks:

| Option | Result |
| --- | --- |
| **Keep the VM (chosen)** | Storage, snapshots, and file backups work while the cluster is down. |
| Proxmox takes the disks | Frees memory, but you lose the TrueNAS interface and rebuild sharing, snapshots, and alerts by hand. Proxmox staff have [discouraged extra services on the host][pve-nfs]. |
| Talos takes the disks | Every Talos reboot stops storage, and the cluster would depend on storage that it runs itself. |

TrueNAS [doesn't recommend virtualizing][truenas-ram] production systems, but if you
do, it says to pass through the whole disk controller, as you do now. Reconsider only
if memory is still short after Docker is removed.

### Repository layout

This follows the [structure Flux documents][flux-repo], and every app folder looks
the same:

```text
kubernetes/
  clusters/home/        what Flux applies, and in which order
  infrastructure/
    controllers/        Cilium, cert-manager, External Secrets, and others
    configs/            gateways, policies, storage classes
  monitoring/           Prometheus, Grafana, alerts, dashboards
  apps/<name>/          one folder per app, with its database
talos/                  machine config patches
tofu/talos/             the VM
docs/runbooks/          one page per alert or recovery task
```

- Cilium and its Gateway API definitions are installed first, because Flux needs a
  network. Flux then takes over the same Helm release. The definitions are upgraded
  before Cilium.
- Flux applies the rest in a declared order, and waits for each step to be healthy:
  controllers, secrets and storage, gateways and policies, monitoring, then apps.
- Helm drift correction is turned on. Without it, Flux doesn't undo manual changes to
  Helm releases.
- Use each project's own Helm chart with few overrides, and comment only overrides that
  aren't obvious.
- Renovate proposes updates. Platform updates are never merged automatically, because
  merging deploys them. Nothing uses a `latest` tag.
- No custom scripts or templating unless Flux and Helm can't do the job.

### App storage and backups

The June design copied live volumes for 18 apps with VolSync in `Direct` mode.
That isn't a point-in-time copy, so a running SQLite database could be
backed up corrupt. VolSync's automatic restore also [requires snapshots][volsync],
which the chosen storage didn't have.

The storage trial passed on the real cluster on 25 December, so app volumes use OpenEBS LVM
LocalPV, and the fallback isn't needed. The trial restored a local snapshot, made three
backups to Backblaze, deleted the original volume, and restored the newest data from
Backblaze. Pruning also worked with the key that can't permanently delete, and a full check
of the backup found no errors. It used about 20 MiB of test data, not a real app.

The two options were:

1. **Preferred:** OpenEBS LVM LocalPV with thin volumes, on its own virtual disk.
   It supports snapshots and lists Talos as supported. The snapshot class must not
   set `snapSize`, because that makes [snapshots that can't be restored][lvm-snapshot]. An alert covers the
   pool filling up. ZFS LocalPV was dropped because it adds a second
   ZFS cache inside the VM. Mayastor was dropped because it
   [needs three nodes][mayastor].
1. **Fallback:** local-path-provisioner, which worked here in November. Each app
   then stops briefly at night while its data is copied.

Each kind of data has one backup path to Backblaze B2, and all of it is encrypted
before it leaves the house:

| Data | Path | Why |
| --- | --- | --- |
| App volumes | VolSync with restic, nightly | restic is VolSync's [backup mover][volsync-movers]. Its other movers copy or sync. |
| Miniflux database | Nightly `pg_dump`, then VolSync with restic | Simple, and easy to restore. You accepted losing up to a day of changes on 24 December. A failed night would lose more, so an alert covers the age of the last good dump. |
| Immich database | Nightly `pg_dump` into the same TrueNAS dataset as its photos, then the snapshot | Immich says stopping its server is safest, and otherwise to [save the database first and the files second][immich-backup]. The worst case is then usually a photo that has to be added again. |
| Nextcloud database | The same, in maintenance mode until the snapshot is taken | Nothing can change in between, so the database and files match. |
| Photos, files, music, audiobooks | TrueNAS Cloud Sync from a snapshot, with remote encryption on | Works when the cluster is down. The older jobs use only Backblaze's server-side encryption, so new encrypted jobs started in a new bucket on 25 December. The old jobs and copies stay until a restore from the new ones works. |

This replaces the AWS design in that earlier plan, because it needs no
off-site server. Backblaze can't read file contents, but it can see the names of the
large files, because TrueNAS [documents problems with encrypting names][truenas-sync].
Cloud Sync also doesn't keep Nextcloud's file permissions, so the restore test covers
resetting them.

A paper recovery kit, kept outside the house, holds everything needed without this
server, the laptop, or a 1Password login: account recovery codes, encryption passwords
and salts, the Backblaze keys, and the Talos secrets.

**Accepted risk: there's no second copy at home.** Snapshots share a pool with the
originals, so losing the pool leaves only Backblaze. You accepted this on 24 December,
and no external disk is planned.

To stop a hacked cluster from erasing backups, its Backblaze key can't delete old
versions, and the bucket keeps replaced or deleted files for 30 days. Object Lock isn't assumed: restic
reuses old files, so [locking them once doesn't protect them][restic-lock].

## Phases

The following diagram shows the order of work and the two decisions that are
yours:

```mermaid
flowchart TD
    P0[0. Safety net and RAM] --> P1[1. Empty cluster]
    P1 --> P2[2. Two pilot apps]
    P2 --> D1{You: worth continuing?}
    D1 -->|No| Stop[Keep Compose]
    D1 -->|Yes| P3[3. Move apps in waves]
    P3 --> P4[4. Soak and restore drill]
    P4 --> D2{You: sign off?}
    D2 -->|Yes| P5[5. Remove Docker]
```

| Phase | Work | Exit criteria |
| --- | --- | --- |
| 0. Safety net | Repair off-site backups. Save the credentials that exist only on this server or laptop. | The installed RAM module is the one that passed MemTest86 in May, with no ECC errors logged. Host memory, disk space, and pool health are measured. Every kind of irreplaceable data, audiobooks included, has a current encrypted off-site copy, and one of each has been restored. |
| 1. Empty cluster | Build the VM, platform, and storage trial. | Criteria C1–C6 pass, using a throwaway app, then 7 days without an unplanned restart. |
| 2. Pilot | Move Miniflux (PostgreSQL) and Audiobookshelf (SQLite and NFS). | Both meet the app definition of done, and one has been rolled back to Docker and moved again. You compare RAM, restore time, and upkeep with limits agreed before the pilot starts. |
| 3. Waves | See the next table. | Every app meets the app definition of done. |
| 4. Soak | Everything runs on Kubernetes. Docker apps are stopped but intact. | 14 days without an unresolved alert, and C7–C8 pass. |
| 5. Decommission | Starts only after your written sign-off. | The project definition of done is met. |

The waves run in this order:

| Wave | Apps | Reason |
| --- | --- | --- |
| 1 | Radarr, Sonarr, Lidarr, Prowlarr, Recyclarr, qBittorrent, qbitwebui, SABnzbd | Frees the most memory, and the data is replaceable |
| 2 | Immich | Second-largest; runs on CPU until wave 6 |
| 3 | Nextcloud, cron, and Collabora | Database and files must match |
| 4 | CouchDB, Pinchflat, Tautulli, Seerr | Low risk and few dependencies |
| 5 | Pocket ID | Other logins depend on it, so it moves alone |
| 6 | Plex and Jellyfin | The iGPU moves in this window |

Traefik, the socket proxy, Portainer, and Beszel are replaced, not moved.

### How one app moves

1. Test the app on the cluster with a restored copy of its data. Media is
   mounted read-only, and outgoing jobs are off.
1. Remove the app's stack from Portainer and keep its volumes. Stopping it isn't
   enough, because a Git update could start it again.
1. Snapshot its files on TrueNAS and its database at the same moment.
1. Copy the final data at the same app version, and compare checksums or row counts.
1. Start it on Kubernetes, and point its hostname at the new gateway in public DNS
   and on the router.
1. Leave the Docker volume untouched until phase 5.

To roll back, stop the Kubernetes app in Git, restore the matching files and database
from the snapshot, restore the hostname, and redeploy the Docker stack. Starting Docker
without restoring the files would pair an old database with newer files. Data written
since the move is lost unless it's exported first, so problems need to be found early.
Each app is checked straight after its move, and again after 48 hours. App upgrades
wait until that second check passes.

## Acceptance criteria

| ID | Criterion | Proof |
| --- | --- | --- |
| C1 | The cluster rebuilds from Git and 1Password alone | Destroy the VM and rebuild it. Record the time and every manual step. This proves the platform only; C7 covers the data. |
| C2 | It survives restarts | Restart the Talos VM, TrueNAS, the router, and the Proxmox host in turn. Everything recovers without help. |
| C3 | Memory has headroom | At peak load, the node keeps 15% available, the host keeps 2 GiB available, and nothing is OOM-killed. |
| C4 | The disk is fast enough | etcd WAL fsync p99 stays [under 10 ms][etcd] during a backup. |
| C5 | Admin pages are closed | From the main Wi-Fi without Tailscale, KDS, guest, and the tailnet accounts of friends and the people you share with, every admin address fails. A phone at home with Tailscale on reaches Immich directly. Friends and KDS reach only `media`. Asking the `media` address for an admin hostname fails, and the `media` gateway refuses a route from an admin app's namespace. An ordinary pod can't reach the `admin` address, a node port, TrueNAS, or either cluster API. With Pocket ID stopped, new logins fail, and existing sessions end within a day. Large uploads and WebSockets work, and all of this still holds after the router and the node restart. |
| C6 | Alerts show in Grafana | Stop an app and fail a backup. Each one shows as firing in Grafana, and clears once fixed. |
| C7 | Everything restores from off-site | With the Docker VM off, restore every app into a second, empty cluster, using only Git, B2, and the paper recovery kit. TrueNAS and the 1Password login are off limits. Photos open and files sync. |
| C8 | Nothing is lost | File checksums match, and database row counts match the source at cutover. |

### An app is done when

- Its real function works, for example playing a video or syncing a note, not
  just its health check.
- Its data matches the source, and it has been restored once from off-site.
- It has memory limits, a default-deny network policy, and a pinned image.
- Its login and network access match its `admin`, `home`, or `media` class.
- It has run for 48 hours without an unexplained restart.

### The project is done when

- Every criterion passes, and you have signed off in writing.
- VM 102, the Compose files, the Docker roles, and their CI are removed.
- A final copy of the docker-host disk is kept for 30 days.
- The docs describe only the new platform, the working tree is clean, and
  `simplification-plan.md` is updated or removed.

## Working rules

- **One result page per phase:** what was tested, the result, and what failed.
  Raw logs stay out of Git.
- **Existing tools before new code:** a script needs a reason, and there are no
  custom test harnesses.
- **Two failures on the same problem:** stop, find the cause, and change one
  thing at a time.
- **Done without asking:** repository work, everything inside the new VM, waves 1
  and 4, and the DNS records for the apps in those waves.
- **Agreed with you first:** other changes to TrueNAS, the router, the tailnet policy,
  or Proxmox; a time for waves 2, 3, 5, and 6; and anything that deletes data.

These tests can show that each criterion is met. They can't guarantee that
nothing will ever fail, which is why rollback stays available until phase 5.

## Not yet verified

- Memory use of the monitoring stack on the real cluster.
- Restores of the encrypted photos, audiobooks, and music.
- A production Let's Encrypt certificate.
- Logins through oauth2-proxy and Pocket ID, including when sessions expire.
- Peak container memory. The recorded peaks cover only the hours since docker-host's
  last restart.
- Fixed routes from this router to Cilium's addresses, and whether one gateway
  refuses another's hostnames.
- Restoring a backup made by the live Immich 4.0.1 server. A backup made on a copy was
  restored.
- The subnet router pod reaching the gateway addresses, and whether devices connect to
  it directly or through Tailscale's slower relays.
- iGPU passthrough to a Talos VM on this server.

[pr-2180]: https://github.com/mich-murphy/home-infra/pull/2180
[pr-2181]: https://github.com/mich-murphy/home-infra/pull/2181
[alloy-logs]: https://grafana.com/docs/alloy/latest/reference/components/loki/loki.source.kubernetes/
[cilium-46010]: https://github.com/cilium/cilium/issues/46010
[cilium-48706]: https://github.com/cilium/cilium/issues/48706
[cilium-49297]: https://github.com/cilium/cilium/issues/49297
[cilium-ingress]: https://docs.cilium.io/en/v1.20/network/servicemesh/gateway-api/gateway-api/
[cilium-k8s]: https://docs.cilium.io/en/v1.20/network/kubernetes/compatibility/
[cilium-kpr]: https://docs.cilium.io/en/v1.20/network/kubernetes/kubeproxy-free/
[cilium-l2]: https://docs.cilium.io/en/v1.20/network/l2-announcements/
[cnpg-drain]: https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/docs/src/kubernetes_upgrade.md
[cnpg-faq]: https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/docs/src/faq.md
[etcd]: https://etcd.io/docs/v3.6/faq/
[flux-repo]: https://fluxcd.io/flux/guides/repository-structure/
[gep-1494]: https://gateway-api.sigs.k8s.io/geps/gep-1494/
[immich-backup]: https://docs.immich.app/administration/backup-and-restore/
[immich-pg]: https://github.com/immich-app/immich/blob/v3.4.3/docs/docs/administration/postgres-standalone.md
[immich-pg-image]: https://github.com/immich-app/base-images/blob/main/postgres/README.md
[loki-chart]: https://github.com/grafana-community/helm-charts/blob/main/charts/loki/values.yaml
[lvm-snapshot]: https://github.com/openebs/lvm-localpv/blob/develop/docs/snapshot.md
[mayastor]: https://openebs.io/docs/quickstart-guide/prerequisites
[pg-versions]: https://www.postgresql.org/support/versioning/
[pve-nfs]: https://forum.proxmox.com/threads/cant-seem-to-share-zfs-pool-out-via-nfs-on-5-1.37945/
[restic-lock]: https://forum.restic.net/t/backblaze-object-lock-ransomware-protection/6651
[talos-matrix]: https://docs.siderolabs.com/talos/v1.15/getting-started/support-matrix
[talos-pve]: https://docs.siderolabs.com/talos/v1.15/platform-specific-installations/virtualized-platforms/proxmox
[truenas-ram]: https://www.truenas.com/docs/scale/25.10/gettingstarted/scalehardwareguide/
[truenas-sync]: https://www.truenas.com/docs/scale/25.10/scaletutorials/dataprotection/cloudsynctasks/
[volsync]: https://volsync.readthedocs.io/en/stable/usage/volume-populator/index.html
[volsync-movers]: https://volsync.readthedocs.io/en/stable/usage/index.html
