# Kubernetes migration design

See [#2190][issue-2190] for migration progress.

The goal is to run every app on a new Talos Linux cluster, built beside the
live Docker host. Docker stays live until you sign off, and is then removed.

This design replaces one line of an earlier plan that isn't published here: "Compose on one
Docker VM; no Kubernetes". The reason given there still holds. One physical
server gains no high availability from Kubernetes. What it can gain is
automatic reconciliation from Git, a rebuildable platform, and enforced
network policy. The pilot in phase 2 tests whether that's worth the cost.

## Design lessons

Move one app or dependency group at a time. Size the VM first. On a single
host, multiple control planes do not give hardware redundancy. Change one
thing at a time when diagnosing a host failure.

## Capacity

RAM decides whether both platforms can run together.

| Item | Measured |
| --- | --- |
| Host RAM | 31,834 MiB, in one of four slots |
| Host RAM available with TrueNAS and Docker running | 5,867 MiB |
| Docker containers at idle | About 4.3 GiB |
| Talos, Kubernetes, and Cilium with no apps | About 2.1 GiB working set |
| Host RAM available with all three VMs running | 4,088 MiB |
| Cluster VM RAM available before monitoring | 3,312 of 5,836 MiB |

The server has 32 GB, so Docker shrinks as apps leave and the cluster takes the
space. These targets, in GiB, are estimates to confirm at each step:

| Step | TrueNAS | Docker | Talos | Host and ARC | Spare |
| --- | --- | --- | --- | --- | --- |
| Docker only | 10 | 10 | 0 | 5 | 6 |
| Empty cluster | 8 | 8 | 6 | 5 | 4 |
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
- Take the step to 4 GiB for Docker and 11 GiB for Talos in two parts:
  1. Before shrinking Docker, measure what stays on it at startup and at peak. Go ahead
     only if at least 15% of the smaller VM's usable memory stays free, without
     sustained swapping.
  1. Shrink Docker. Check its NAS mounts, services, and Jellyfin's hardware
     transcoding, then a normal night of backups.
  1. Grow Talos only after that. Any memory-heavy rehearsal runs between the two parts,
     and its volume must be gone before Talos grows.
- Limit heavy jobs, such as unpacking and photo processing, to one at a time.
- If C3 fails, stop. The choices are then fewer platform parts or more RAM.

Monitoring is the largest addition to the platform. With Loki included from the start,
it's estimated at 1.4–2.7 GiB. Phase 1 measures the real figure on the empty cluster,
before any app moves.

## Design

| Area | Choice | Why |
| --- | --- | --- |
| Topology | One Talos VM as control plane and worker | Three VMs would still fail together with the server. |
| Versions | Talos 1.15.x and Kubernetes 1.36.x | Use a [supported Talos release][talos-matrix]. Cilium 1.20 [lists Kubernetes only up to 1.36][cilium-k8s]. |
| VM | OVMF, q35, `host` CPU, VirtIO SCSI (not Single), no ballooning | [Talos guidance for Proxmox][talos-pve]. |
| Machine config | `talosctl` patches in Git, secrets in 1Password | No extra tool. talhelper is archived. |
| VM provisioning | OpenTofu, in a new root with its own state | The old root state is lost, so a new root can't touch the live VMs. |
| GitOps | Flux, with its install files in Git | Already known here, and fewer moving parts than Flux Operator. `flux bootstrap` isn't used, because it pushes to `main`, and an admin account can bypass the pull request rule. The repo is public, so Flux reads it without a key. The Flux MCP server needs the operator, so AI agents use the read-only `flux` CLI instead. |
| App packaging | bjw-s app-template, plain manifests for exceptions | June's hand-written manifests repeated the same six files per app. |
| Network | Cilium 1.20.x, replacing kube-proxy | One component for pod networking, policy, load balancing, and ingress. The single-node Talos bug that pinned the June design is [closed][cilium-46010]. |
| Service addresses | Cilium LB IPAM, with a fixed route on the MikroTik router for each address | With one node, the next hop never changes, so BGP would add a moving part for no gain. The addresses sit outside every existing subnet, so all traffic to them passes the router's firewall. Cilium BGP becomes the choice if a second node is added. L2 announcements are still [beta][cilium-l2]. |
| Ingress | Cilium Gateway API, with separate `admin`, `home`, and `media` gateways and addresses | Nothing extra to run. Envoy Gateway separates the gateways better, but by default it reserves 1.75 GiB. See [Network rules](#network-rules) for the trade-off. |
| Login | Native OIDC to Pocket ID where the app supports it. oauth2-proxy sits in front of apps with no login. | Admin pages need both an allowed network and a login. Cilium's own external auth is new in 1.20 and [experimental][gep-1494] in Gateway API. |
| Tailnet access | One Tailscale subnet router pod, without the operator, that advertises only the gateways' Tailscale addresses. See [Home and away](#home-and-away). | Friends use machine sharing, which [doesn't carry subnet routes][ts-sharing]. They get a separate shared device that reaches only Plex and Seerr. Proxmox stays on the tailnet for recovery. |
| App names | One record per app in public DNS, pointing at its gateway's Tailscale address, and one on the router, pointing at its home address | Separate records let apps move one at a time. On RouterOS a wildcard wins over an app's own record, so the router lists every Docker app by name instead. |
| Secrets | External Secrets with the 1Password SDK, read-only vault | Existing secrets keep working if 1Password is unreachable. Values refresh once a day, because the account allows 1,000 requests a day. To refresh one sooner, run `kubectl annotate externalsecret <name> -n <namespace> force-sync=$(date +%s) --overwrite`. |
| Media | Static NFS volumes, NFSv4, `hard` | Same behavior as today. |
| Databases | One plain PostgreSQL per app, with no operator | See [Databases](#databases). Apps on SQLite stay on SQLite. |
| GPU | Intel GPU device plugin shared by Plex and Jellyfin | Whole-device passthrough moves once; Immich acceleration is a later change. |
| Monitoring | kube-prometheus-stack, Loki, and Alloy | One set of tools for metrics, logs, alerts, and dashboards. See [Monitoring and AI debugging](#monitoring-and-ai-debugging). |
| File storage | Keep the TrueNAS VM | Storage keeps running when the cluster restarts or is rebuilt. See [Why TrueNAS stays separate](#why-truenas-stays-separate). |
| CI | Render every Flux resource, validate schemas, scan for secrets | The gate runs on every pull request. |

### Home and away

Plex and Jellyfin go straight through the router at home, because not every TV can run
Tailscale. Every other app uses Tailscale, at home and away:

| Gateway | At home | Away |
| --- | --- | --- |
| `home` | Tailscale | Tailscale, for you and the people you share with |
| `media` | Direct, from the main and KDS Wi-Fi or MGMT | Tailscale, your devices only |
| `admin` | Tailscale, or directly from MGMT | Tailscale, your devices only |

- **Why `admin` differs:** the router sees only that a device is on the main Wi-Fi, not
  whose it is. Tailscale checks the device and its owner. MGMT keeps a way in if
  Tailscale is down.
- **`home` and `media` each have two addresses.** The router pod advertises only
  the second one. If it advertised the home address, a device at home with Tailscale on
  could take the slower route. Cilium's gateway accepts several addresses.
- **DNS picks the route.** For `media`, the router answers with the home address, and
  public DNS with the Tailscale one. A device at home that skips the router's DNS still
  works, but over Tailscale. For `home`, both answer with the Tailscale address.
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

Envoy Gateway separates gateways better, because each of its
gateways has its own proxy that app policies can tell apart. The design uses Cilium to save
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
- **Immich keeps its original search models**, through
  `MACHINE_LEARNING_MODEL_REVISION=main`. The setting has to move to Kubernetes with it.
  Version 4's default models would make new photos less comparable with the stored search
  data, unless every photo is reprocessed.

### Monitoring and AI debugging

| Part | Role | When |
| --- | --- | --- |
| Prometheus and Grafana | Metrics and dashboards, 7 days kept, 60-second interval | Phase 1 |
| Exporters for Proxmox, TrueNAS, and the router | Disk health, pool state, and host memory | Phase 2 |
| Loki and Alloy | Logs and Kubernetes events, 7 days kept to match the metrics. Alloy collects them, Loki stores them, and Grafana shows them beside the metrics. | Phase 1 |

Prometheus evaluates alerts and Grafana shows them. There is no alert
forwarding, and a dead server shows nothing.

Loki runs as a single process on a local volume. The Docker containers wrote about
0.36 MB of logs in one quiet hour, or roughly 9 MB a day at that rate, so
one process is plenty. The [Loki chart][loki-chart] turns on two memory caches by
default, sized at 8 GB and 1 GB. Both are turned off, along with its canary and
gateway. Alloy reads logs through the Kubernetes API, so it needs
[no privileged access][alloy-logs].

Tempo is left out, because nothing here produces traces. Talos doesn't expose etcd
metrics by default, so the machine config turns them on, to measure disk speed for C4.
Scheduler and controller metrics stay off. Alerts for kube-proxy, multi-node setups, and
30-day availability are turned off.

**No dedicated service probes the apps.** Check each app before and after
its move from devices on networks that should and should not reach it.

An AI agent on your laptop gets the same evidence you do, and can't change
anything:

- The official Grafana MCP server, with write tools off and a Viewer account. It was tested
  on a throwaway Grafana.
- The Talos `os:reader` role, and Cilium's Hubble for blocked connections.
- Every alert links to a runbook, either upstream or in `docs/`.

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

App volumes use OpenEBS LVM LocalPV. The storage trial used disposable data.

The two options were:

1. **Preferred:** OpenEBS LVM LocalPV with thin volumes, on its own virtual disk.
   It supports snapshots and lists Talos as supported. The snapshot class must not
   set `snapSize`, because that makes [snapshots that can't be restored][lvm-snapshot]. An alert covers the
   pool filling up. ZFS LocalPV was dropped because it adds a second
   ZFS cache inside the VM. Mayastor was dropped because it
   [needs three nodes][mayastor].
1. **Fallback:** local-path-provisioner. Each app
   then stops briefly at night while its data is copied.

Each kind of data has one backup path to Backblaze B2, and all of it is encrypted
before it leaves the house:

| Data | Path | Why |
| --- | --- | --- |
| App volumes | VolSync with restic, nightly | restic is VolSync's [backup mover][volsync-movers]. Its other movers copy or sync. |
| Miniflux database | The same as other app volumes | The whole database is on one volume, so PostgreSQL allows [a snapshot while it runs][pg-snapshot]. A restored copy replays its log on first start. This needs no separate dump job, and one alert covers every app. |
| Immich database | Nightly `pg_dump` into the same TrueNAS dataset as its photos, then the snapshot | Immich says stopping its server is safest, and otherwise to [save the database first and the files second][immich-backup]. The worst case is then usually a photo that has to be added again. |
| Nextcloud database | The same, in maintenance mode until the snapshot is taken | Nothing can change in between, so the database and files match. |
| Photos, files, music, audiobooks | TrueNAS Cloud Sync from a snapshot, with remote encryption on | Works when the cluster is down. Keep old copies until an encrypted restore works. |

This replaces the AWS design in that earlier plan, because it needs no
off-site server. Backblaze can't read file contents, but it can see the names of the
large files, because TrueNAS [documents problems with encrypting names][truenas-sync].
Cloud Sync also doesn't keep Nextcloud's file permissions, so the restore test covers
resetting them.

A paper recovery kit, kept outside the house, holds everything needed without this
server, the laptop, or a 1Password login: account recovery codes, encryption passwords
and salts, the Backblaze keys, and the Talos secrets.

**Accepted risk: there's no second copy at home.** Snapshots share a pool with the
originals, so losing the pool leaves only Backblaze.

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
    P3 --> P4[4. Restore drill]
    P4 --> D2{You: sign off?}
    D2 -->|Yes| P5[5. Remove Docker]
```

| Phase | Work | Exit criteria |
| --- | --- | --- |
| 0. Safety net | Repair off-site backups. Save the credentials that exist only on this server or laptop. | The installed RAM module is the one that passed MemTest86, with no ECC errors logged. Host memory, disk space, and pool health are measured. Every kind of irreplaceable data, audiobooks included, has a current encrypted off-site copy, and one of each has been restored. |
| 1. Empty cluster | Build the VM, platform, and storage trial. | Criteria C1–C6 pass, using a throwaway app. |
| 2. Pilot | Move Miniflux (PostgreSQL) and Audiobookshelf (SQLite and NFS). | Both meet the app definition of done, and one has been rolled back to Docker and moved again. |
| 3. Waves | See the next table. | Every app meets the app definition of done. |
| 4. Restore drill | Everything runs on Kubernetes. Docker apps are stopped but intact. | No alert is unresolved, and C7–C8 pass. |
| 5. Decommission | Starts only after your written sign-off. | The project definition of done is met. |

The waves run in this order:

| Wave | Apps | Reason |
| --- | --- | --- |
| 1 | CouchDB, Pinchflat | Low risk and few dependencies |
| 2 | Radarr, Sonarr, Lidarr, Prowlarr, Recyclarr, qBittorrent, qbitwebui, SABnzbd | One dependency group; see [restore and rollback](arrs-cutover.md) |
| 3 | Seerr | [Moves separately](media-cutover.md#seerr-cutover), after the download group |
| 4 | Nextcloud with cron and Collabora, and Immich | Both need more cluster memory first. Nextcloud's database and files must match. Immich runs on CPU until wave 6. |
| 5 | Stage Plex and Tautulli | Leave Plex on Docker hardware until wave 6 |
| 6 | Plex, Tautulli and Jellyfin | One GPU handover after owner approval. Verify hardware transcodes and friends’ access. |
| 7 | Pocket ID | Last, because other logins depend on it; use the [separate window](pocket-id-cutover.md) |

Traefik, the socket proxy, Portainer, and Beszel are replaced, not moved.

### How one app moves

Use Git for production activation and rollback. Do not suspend Flux or patch
live replica counts. Follow the app runbook for data checks, dependency order
and access fences. Rehearse on separate data with jobs off and shared files
read-only. For Plex, rehearse with disposable config only.

1. Stage the app at zero replicas in Git, with no routes or backup schedule.
   Check the applied revision, claims, secrets and actual pods. Zero replicas
   neither removes routes nor stops VolSync. Verify there is no scheduled
   source or active mover for the target before copying. Dependencies needed
   for a restore may be started separately through Git; keep the app off.
2. Open the activation PR and get green CI while Docker still serves traffic.
   The PR starts the app, adds its routes and backup schedule, and removes the
   old Compose file, its `docker/portainer-stacks.yaml` entry and Docker DNS
   name. Stage the router's gateway mapping in Git without applying it yet.
   For a shared Compose file, use a rollback profile instead of deleting the
   service from the file; test the default service list and keep active DNS and
   CI inventory consistent. The hostname check reads Compose `Host(...)` rules
   even for profiled services. Remove the old rule in Git with the DNS name;
   the retained container keeps its labels. Portainer can delete it when its
   service disappears from a Compose file that remains. A rollback profile
   (for example, `profiles: [rollback]`) or removing the whole file avoids that.
3. Fence clients, jobs and Docker redeploys. Record the old restart policy.
   Set `docker update --restart=no <container>`, stop it cleanly and verify
   both the stop and the policy. Keep the container and its volumes. Take any
   required matching NAS snapshot and database copy. Copy the stopped data at
   the same app version and compare files or database contents before merging.
   Use a fresh target and remove copy helpers before starting the app. Skip
   `lost+found` only if it is a real directory and you can prove it is empty;
   stop if it is unreadable or contains files.
4. Merge the activation PR. Wait for Flux to apply that revision and verify
   the workloads, routes and backup configuration. Check TLS and real app
   behavior on both the LAN and tailnet gateway addresses using the production
   hostname without changing DNS. Check allowed and denied clients. Verify a
   fresh successful backup and any app-specific restore gate. A DNS override
   is not an access fence.
5. Apply the router mapping and change public DNS. Check answers and TTLs on
   both paths, then repeat the client tests. Keep Docker stopped and leave its
   data intact. Resume jobs only after acceptance. Do not upgrade during the move.

**Before merge:** if aborting, keep the cluster app off and start the retained
Docker container. Check it before restoring its restart policy and automation.

**After merge:** freeze access and jobs, revert the activation PR, and wait
for Flux to apply the revert. Verify the cluster app, routes and scheduled
backups are off, and that no writer, helper or mover remains. Keep redeploys
held. Start the retained Docker container and check it, then switch router and
public DNS back. Restore the old restart policy and automation only after
Docker is healthy and the cluster is fenced. Keep newer cluster data separately
if it may be needed. The retained Docker copy loses changes made on Talos since
the move. A Git revert does not undo NAS writes. For paired database and file
state, restore or transfer a matching pair before restarting Docker. See the
[small app restore checks](small-apps-cutover.md) for their retained state.

## Acceptance criteria

| ID | Criterion | Proof |
| --- | --- | --- |
| C1 | The cluster rebuilds from Git and 1Password alone | Destroy the VM and rebuild it. Record the time and every manual step. This proves the platform only; C7 covers the data. |
| C2 | It survives restarts | Restart the Talos VM, TrueNAS, the router, and the Proxmox host in turn. Everything recovers without help. |
| C3 | Memory has headroom | At peak load, the node keeps 15% available, the host keeps 2 GiB available, and nothing is OOM-killed. |
| C4 | The disk is fast enough | etcd WAL fsync p99 stays [under 10 ms][etcd] during a backup. |
| C5 | Admin pages are closed | From the main Wi-Fi without Tailscale, KDS, guest, and the tailnet accounts of friends and the people you share with, every admin address fails. A phone at home with Tailscale on reaches Immich directly. KDS reaches only `media`, and friends reach only Plex and Seerr. Asking the `media` address for an admin hostname fails, and the `media` gateway refuses a route from an admin app's namespace. An ordinary pod can't reach the `admin` address, a node port, TrueNAS, or either cluster API. With Pocket ID stopped, new logins fail, and existing sessions end within a day. Large uploads and WebSockets work, and all of this still holds after the router and the node restart. |
| C6 | Alerts show in Grafana | Stop an app and fail a backup. Each one shows as firing in Grafana, and clears once fixed. |
| C7 | Everything restores from off-site | With the Docker VM off, restore every app into a second, empty cluster, using only Git, B2, and the paper recovery kit. TrueNAS and the 1Password login are off limits. Photos open and files sync. |
| C8 | Nothing is lost | File checksums match, and database row counts match the source at cutover. |

### An app is done when

- Its real function works, for example playing a video or syncing a note, not
  just its health check.
- Its data matches the source, and it has been restored once from off-site.
- It has memory limits, a default-deny network policy, and a pinned image.
- Its login and network access match its `admin`, `home`, or `media` class.
- It hasn't restarted without an explanation since its move.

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
  and 2, and the DNS records for the apps in those waves.
- **Agreed with you first:** other changes to TrueNAS, the router, the tailnet policy,
  or Proxmox; a time for waves 3, 4, 5, and 7; and anything that deletes data.

These tests can show that each criterion is met. They can't guarantee that
nothing will ever fail, which is why rollback stays available until phase 5.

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
[issue-2190]: https://github.com/mich-murphy/home-infra/issues/2190
[loki-chart]: https://github.com/grafana-community/helm-charts/blob/main/charts/loki/values.yaml
[lvm-snapshot]: https://github.com/openebs/lvm-localpv/blob/develop/docs/snapshot.md
[mayastor]: https://openebs.io/docs/quickstart-guide/prerequisites
[pg-snapshot]: https://www.postgresql.org/docs/current/backup-file.html
[pve-nfs]: https://forum.proxmox.com/threads/cant-seem-to-share-zfs-pool-out-via-nfs-on-5-1.37945/
[restic-lock]: https://forum.restic.net/t/backblaze-object-lock-ransomware-protection/6651
[talos-matrix]: https://docs.siderolabs.com/talos/v1.15/getting-started/support-matrix
[talos-pve]: https://docs.siderolabs.com/talos/v1.15/platform-specific-installations/virtualized-platforms/proxmox
[truenas-ram]: https://www.truenas.com/docs/scale/25.10/gettingstarted/scalehardwareguide/
[truenas-sync]: https://www.truenas.com/docs/scale/25.10/scaletutorials/dataprotection/cloudsynctasks/
[volsync]: https://volsync.readthedocs.io/en/stable/usage/volume-populator/index.html
[volsync-movers]: https://volsync.readthedocs.io/en/stable/usage/index.html
[ts-sharing]: https://tailscale.com/docs/features/sharing
