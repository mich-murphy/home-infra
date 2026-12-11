# Talos production build and service cutover

**Unproven:** nothing has run on prod. Every production action below is unproven, including cold runs on the real originals, even where a component worked on dev. The cold `dump` and `verify` code has run against stopped local stand-ins seeded from accepted dumps (Seerr also with a restore; Pinchflat, the three download clients, Radarr, Prowlarr, Tautulli, Pocket-ID, Recyclarr, Audiobookshelf, CouchDB, Jellyfin and Plex), with a non-empty SQLite WAL where the app has one. Wallabag, Miniflux, Immich and Nextcloud have run cold with the app containers exited and the database running: Nextcloud with its full tree and data directory, Immich with its real model cache and sparse files at the recorded photo paths and sizes (photo content is not tested cold). The four arrs have also run cold together in one dump. Stand-in cold dumps of every app were then restored on dev with the holds on (for Immich the database, and its model cache by a cold `cache` run). That exercises the scripts, not docker-host. Stop at a failed gate; do not bypass isolation to make a check pass. Evidence and version sources: [migration brief](../kubernetes-migration.md), [platform decisions](platform-decisions.md), [Kubernetes README](../../kubernetes/README.md), and the manifests and scripts named below.

## 1. What is needed from you before prod can start

| Order | What to do and where (unproven) | Unblocks |
| --- | --- | --- |
| 1 | Unlock 1Password if it blocks publishing the reviewed branch. Approve the Proxmox Tailscale SSH check at the full URL shown by the current SSH session; it is generated for that check. | Git publication and Proxmox inspection, VM and console access. |
| 2 | Inspect current headroom in Proxmox. The brief's options are “stop the UniFi VM as the README describes (about 2 GiB), fit the second 32 GB DIMM, or accept a small node with services proven one at a time.” | VM sizing and app staging. |
| 3 | Decide Beszel: the brief calls this the “keep-or-drop decision”. If kept, the Talos agent and route need proof, after Pocket-ID. Leave the original in place pending the decision. | Monitoring and whether its DNS moves. There is no Beszel cutover below. |
| 4 | Decide Nextcloud preflight: “leave Nextcloud off on prod until cutover (dev is the rehearsal), or give prod a separate writable copy of the data to prove against first, or a writable overlay over the read-only export (untested).” The live dataset must not be the writable rehearsal copy. | Whether to enable Nextcloud and Office before cutover. |
| 5 | Decide who may reach each Gateway before cutover. The brief says Traefik admits MGMT, DFLT, Tailscale and the Docker proxy network for most apps; the likely replacement is “two Gateways with separate addresses, filtered by the router and a CiliumNetworkPolicy”. Decide the separate tailnet path (“Tailscale operator or a subnet route”). | Source-address policy, including apps without their own login. |
| 6 | Check or create the 1Password entries below in vault `kubernetes`; prepare a private way to inject the token. Never paste values into Git, chat or logs. | Talos identity, secret synchronisation, wildcard TLS and app startup. |
| 7 | TrueNAS → Shares → Unix Shares (NFS): add `10.77.20.20` to each export's allowed hosts below. Keep docker-host's entry and the existing identity mapping. | NFS mount and remount checks with the real exports. |
| 8 | Router: for direct administration allow MGMT → `10.77.20.20` on TCP 50000 and 6443; otherwise use the Talos README's tunnel via an SRV host, not docker-host. Apply the approved TCP 80/443 matrix to `10.77.20.30` (internal) and `10.77.20.31` (media), not the whole pool; the kids' VLAN reaches only media. Keep the old rules. Confirm platform DNS, time and access to registries, Git, 1Password and ACME. | Management, trusted TLS and restricted app access. |
| 9 | Before the first night, use Proxmox Datacenter → Backup → `backup-truenas-daily` to exclude VM 200 or accept the nightly backup of both disks. Separately agree a tested backup and restore plan for app state and shared datasets before cutover. | Recovery; a VM backup alone does not capture the TrueNAS datasets. |
| 10 | Give the go-ahead for each batch before stopping anything. Agree its DNS changes, the separate iGPU transfer and outage, and the downloads peer forward (both TCP and UDP 25565 to `10.77.20.32`). | Cutover authority; no original is stopped as a bootstrap or rehearsal step. |

Memory: the host had **3.9 GiB** available. The Talos README recommends **4 GiB**; the brief allows a **3 GiB** proof node if accepted. The dev platform worked at about **2.2 GiB** node working set. The held app workloads request **5,024 MiB** across **29 workloads**; explicit platform requests are **330 MiB**, but some containers request nothing. App requests plus the measured platform working set give about **7.1 GiB** before load, cron and Immich's second worker. **8 GiB** is a starting estimate, not a ceiling. On dev, a node capped at 6 GiB stalled with all fifteen held apps and used 7.4 to 8.4 GiB once the cap was raised, so a 3 or 4 GiB node holds a few apps, not the set. Start platform-only and measure before adding apps; Miniflux alone requests 192 MiB and settled at about 50 MiB on dev.

| 1Password item | Field | Value comes from |
| --- | --- | --- |
| Service account | `token` (Kubernetes Secret key, not an ESO field) | Existing credential scoped to the `kubernetes` vault. |
| New Talos secrets document | Secrets YAML attachment | Talos step 0; use a new bundle, not the proof cluster's identity. |
| `cloudflare` | `credential` | Existing Cloudflare DNS-01 token for the zone. |
| `miniflux` | `db-password`, `admin-password` | Original stack `DB_PASSWORD`, `ADMIN_PASSWORD`. Restored users come from the dump. |
| `wallabag` | `db-password` | Original stack `DATABASE_PASSWORD`. |
| `couchdb` | `admin-password` | Original `COUCHDB_PASSWORD`. |
| `pocket-id` | `encryption-key`, `maxmind-license-key` | Original `ENCRYPTION_KEY` exactly, and `MAXMIND_LICENSE_KEY`. |
| `nextcloud` | `db-password`, `redis-password` | Original `NEXTCLOUD_DB_PASSWORD` (Postgres superuser, not the restored app role) and `NEXTCLOUD_REDIS_PASSWORD`; coordinate any Redis rotation on the target only. |
| `collabora` | `admin-user`, `admin-password` | Original `COLLABORA_ADMIN_USERNAME`, `COLLABORA_ADMIN_PASSWORD`. |
| `immich` | `db-password` | Original Postgres `DB_PASSWORD`. |
| `radarr`, `sonarr` | `api-key` (each) | Each original's own `config.xml`; match its restored state. |
| `recyclarr` | `api-key` | Original stack `RECYCLARR_API_KEY`, or a fresh value of at least 32 characters; the server has no external caller. |
| `qbitwebui` | `encryption-key` | Original `ENCRYPTION_KEY`, which must match carried state and salt. |

TrueNAS server `10.77.20.101`: add the node **once per export**, then check the exact PV mount paths, including children. Do not create new exports for the child mounts merely because they appear here. A dev rehearsal against a throwaway NFS server covered subdirectory mounts, the `ro` option and its removal, and read-only beside read-write mounts of one export; its first mount failed until the path matched what the server shows an NFSv4 client, so check each exact path from the node before admitting an app.

| Export to allow | Exact mount paths to prove |
| --- | --- |
| `/mnt/slow/media` | `/mnt/slow/media` (arrs), `/mnt/slow/media/media` (Jellyfin and Plex), `/mnt/slow/media/media/youtube` (Pinchflat), `/mnt/slow/media/torrents` and `/mnt/slow/media/usenet` (downloads). |
| `/mnt/slow/media/music` | `/mnt/slow/media/music` (Jellyfin and Plex stay read-only; Lidarr is held until cutover). |
| `/mnt/slow/media/audiobooks` | `/mnt/slow/media/audiobooks` (Audiobookshelf; retain the pod's read-only guard). |
| `/mnt/slow/photos` | `/mnt/slow/photos` (Immich; prove read-only first and mapping before writes). |
| `/mnt/slow/owncloud` | `/mnt/slow/owncloud/nextcloud-data` (Nextcloud; check child mount and mapping before the first writer). |

The router, Proxmox and LAN DNS admin URLs are not recorded here. Use the existing LAN DNS authority, not the public DNS-01 zone, to move service records. Record old answers and TTLs; lower the TTL in advance if supported and let the previous TTL expire.

## 2. Building the prod node

Follow [Talos's repository runbook](../../talos/README.md), with talosctl 1.14.7 and a private output directory outside Git. Do not touch the proof VM or merge credentials into default config files. The step names below match that runbook; follow its linked sources and commands.

| Step | Action (unproven) |
| --- | --- |
| 0. Secrets bundle (once) | Generate and securely store a fresh bundle as the new 1Password document; discard the temporary copy once configs and the vault copy are safe. |
| 1. Generate the machine config | Generate the private machine config and use its isolated Talos config. |
| 2. Download the ISO onto the host | Check space and the ISO datastore, then download the pinned image; no publisher checksum is established. |
| 3. Create VM 200 | Verify the ID is free, use approved memory and the two documented disks, and settle the nightly backup choice. |
| 4. First boot | Read the maintenance DHCP address on the serial console and confirm the system disk before installing. |
| 5. Apply the config | Reach the maintenance API directly or via the temporary DHCP tunnel; install, wait for static IP, then detach the ISO. |
| 6. Reach the node | Use the static address directly or tunnel; the tunnel is the Talos endpoint, the target remains `10.77.20.20`. |
| 7. Bootstrap | Bootstrap once; export the stand-alone prod `$KUBECONFIG` and point its API server at loopback only for the tunnel. |
| 8. Cilium: within about 10 minutes | Install Gateway API CRDs first, then the pinned Cilium release with the repository values and release identity for Flux adoption. |
| 9. Health checks | Check Talos health, membership, time, user volume and sysctl; check that the node is Ready without taints. |
| 10. Reset if bootstrap fails | Disposable recovery only; confirm wipe scope before resetting. Do not use this on migrated state. |
| 11. Upgrading Talos | Future maintenance only: snapshot etcd first and keep the config's pin in step; Kubernetes upgrades are separate. |

1. **Unproven — Flux after Cilium (Talos step 8).** Follow `install_cilium` and `install_flux` in `scripts/dev-cluster.sh` for release identity, versions and values, without running the dev script. In `external-secrets`, inject `onepassword-service-account` with key `token` as described in `kubernetes/README.md`. Install the Flux Operator and apply `kubernetes/bootstrap/prod`. Check the configured branch's intended revision and record the resolved Flux `2.10.x` patch. Leave the prod app list empty.
2. **Unproven — platform gate (complete Talos step 9).** Check time is synced, the user volume is Ready at `/var/mnt/local-path-provisioner`, overcommit is `1`, and platform pods and Helm releases are healthy. Verify Cilium adoption, L2 advertisement, `ClusterSecretStore/secrets`, `ClusterIssuer/local-issuer`, wildcard certificate and trusted TLS. Both Gateways should be Accepted and Programmed at `.30` and `.31`; test approved and denied VLAN paths. `infra-crds`, `infra-controllers`, `infra-configs` and `apps` must be Ready at the reviewed revision, with no child app Kustomizations yet. Check static PV definitions and measure memory. Prove claims and exact mounts as each app is admitted. Even Flux reconciling the empty list has only been checked from source, not run.
3. **Unproven — enable one app.** In `kubernetes/clusters/prod/apps/kustomization.yaml`, change `resources: []` to `resources:` for the first app and uncomment `../../../apps/miniflux/ks.yaml`. Later uncomment only the next app's line, with its dependencies already admitted; keep the holds. Review, publish and reconcile the change, then check the child Kustomization, secrets, claims and pod readiness. An empty state can prevent readiness until restore (Recyclarr); don't remove holds to fix that. **Never remove an enabled app's line to stop it.** Flux can prune the namespace and claims, including downloads and Recyclarr state in `arrs`; keep the line and scale down in a prod-only change.

## 3. Cutover, app by app

All numbered steps are **unproven**. Merge current `main` before cutover and recheck source image parity. A redeployment can invalidate a dump or change server identity. Isolated fixtures exercised failed and short source reads, but they did not test a real stop. Require a successful dump before restoring. An unsuccessful default dump can leave some files behind. Do not restore from that directory. Investigate data or identity differences instead of weakening checks. The dev regression found a CouchDB server identity mismatch after an image update recreated the original. For CouchDB, confirm the server identity before moving client traffic. Keep credentials, dumps, and logs private (`umask 077`). Confirm a backup and restore checkpoint for local app state and affected datasets, a quiet client window, and the old DNS and router settings before each batch. Test prod Gateway reach and TLS from the verifier’s host without moving DNS. The scripts use the Gateway address directly.

Use an isolated prod `$KUBECONFIG` and the authorised SSH destination `$MIGRATE_SOURCE_HOST`. For each script, create a fresh private `"<dump dir>"` in persistent storage outside the checkout. Choose a location that system cleanup cannot remove. Do not use a session scratch directory.

Run the commands from the repository root in Bash 5. The macOS system Bash 3.2 does not parse the downloads and Plex scripts. Install the scripts’ tools, including `kubectl`, `jq`, `sqlite3`, and Python 3.9 or later. Use [`pg_restore` from PostgreSQL 19](https://www.postgresql.org/docs/19/app-pgrestore.html) on the laptop for Miniflux dumps. The script decodes the full archive before publishing it. Nextcloud and Immich dumps need `gzip` on the laptop, on docker-host, and in their source PostgreSQL containers. Check that docker-host and those containers have Bash with `pipefail`. Pinchflat dumps run Bash and GNU `find` inside its app container. Plex and the CouchDB cold reader need local Docker. Collabora’s host-side WebSocket check needs Node.js. Do not invoke dev-only samples or secret overrides. Do not enable optional write or sync tests for parity. Keep originals **stopped, not removed**. Leave every listed database running. Keep the original read-only to the scripts.

For every isolated verify, require exit zero and one successful `RESULT`; inspect what was skipped. Audiobookshelf, CouchDB, Jellyfin, Miniflux, Nextcloud, Pocket-ID, Seerr, Tautulli and Wallabag first prove an in-pod local connection and then require blocked public TCP 443 by address and by name. Nextcloud's `verify` also probes from the Collabora pod with the image's OpenSSL; there a refused connection would read as blocked, and a `kubectl` timeout reads as an error. These isolation checks are expected to fail after opening the cutover rule; keep that rule off until strict verification and any required route check pass. Without dev samples, separately agree coverage for real files where sample checks are skipped. Re-run route checks only where shown, before egress; preserve the earlier strict result as parity evidence. Stop before exposure if a gate fails or a route is not Accepted at the current generation. Prod host-curl/TLS is unproven. Every `restore` refuses while a policy named `egress-internet` is applied in its namespace (downloads checks its own policy names and the peers Service); none checks route files or `cron.yaml`.

All `Uncomment` instructions identify the exact commented resource in the named `kustomization.yaml`; reconcile after each gate. All changes to PV `ro` are to `spec.mountOptions` in `kubernetes/infrastructure/configs/prod/volumes.yaml`. Reconcile `infra-configs` first, then remount with the new options; verify the actual mount. Do not edit a PV source or PVC access mode. Keep clients away from the new Gateway routes until their batch is released; old DNS alone is not an access control.

### A. Miniflux — first, no shared mutable export

1. Stop `miniflux`; keep `miniflux-db` running.
2. `SOURCE_STOPPED=1 scripts/migrate/miniflux.sh dump "<dump dir>"`; `scripts/migrate/miniflux.sh restore "<dump dir>"`; `SOURCE_STOPPED=1 scripts/migrate/miniflux.sh verify "<dump dir>"` while isolated. Cold verify still reads the live database.
3. After isolated verify, uncomment `egress-internet.yaml` in `kubernetes/apps/miniflux/app/kustomization.yaml` for feeds.
4. Move `miniflux.local.elmurphy.com` to `10.77.20.30`; verify login and a controlled feed refresh.

### B. Wallabag

1. Stop `wallabag`; keep `wallabag-mariadb` running.
2. `SOURCE_STOPPED=1 scripts/migrate/wallabag.sh dump "<dump dir>"`; `scripts/migrate/wallabag.sh restore "<dump dir>"`; `SOURCE_STOPPED=1 scripts/migrate/wallabag.sh verify "<dump dir>"` while isolated. Cold verify still reads the live database.
3. After isolated verify, uncomment `egress-internet.yaml` in `kubernetes/apps/wallabag/app/kustomization.yaml` for article fetching.
4. Move `wallabag.local.elmurphy.com` to `10.77.20.30`; verify login and a controlled fetch.

### C. CouchDB

1. Quiesce LiveSync clients, then stop `couchdb`.
2. `SOURCE_STOPPED=1 scripts/migrate/couchdb.sh dump "<dump dir>"`; `scripts/migrate/couchdb.sh restore "<dump dir>"`; `SOURCE_STOPPED=1 scripts/migrate/couchdb.sh verify "<dump dir>"` while isolated. The cold reader runs locally without a network.
3. After isolated verify, uncomment `egress-internet.yaml` in `kubernetes/apps/couchdb/app/kustomization.yaml` only if outbound access is needed at cutover. No outbound replication or update checks are configured; the manifest documents this as opt-in, so leave it off otherwise.
4. Move `couchdb.local.elmurphy.com` to `10.77.20.30`; check one real LiveSync client before resuming all others.

### D. Audiobookshelf

1. Stop `audiobookshelf`.
2. `SOURCE_STOPPED=1 scripts/migrate/audiobookshelf.sh dump "<dump dir>"`; `scripts/migrate/audiobookshelf.sh restore "<dump dir>"`; `SOURCE_STOPPED=1 scripts/migrate/audiobookshelf.sh verify "<dump dir>"` while isolated. With no sample, check representative real playback separately.
3. Keep `readOnly: true` at `/data/audiobooks` in `kubernetes/apps/audiobookshelf/app/app.yaml` (the PV has no `ro` option). The original's bind is read-write: uploads and deletes from the UI would need the flag removed, which is an open decision and not a cutover step. After isolated verify, uncomment `egress-internet.yaml` in `kubernetes/apps/audiobookshelf/app/kustomization.yaml` for metadata lookups.
4. Move `audiobookshelf.local.elmurphy.com` to `10.77.20.30`; check playback and client resume.

### E. Pocket-ID — before Immich

1. While the original still runs, `scripts/migrate/pocket-id.sh capture "<dump dir>"` into a new, empty directory: it saves the original's discovery document and public keys, which the cold `verify` compares the copy with. Then stop `pocket-id`.
2. Check the original encryption key is in ESO. `SOURCE_STOPPED=1 scripts/migrate/pocket-id.sh dump "<dump dir>"` into that same directory (it refuses without a valid capture); `scripts/migrate/pocket-id.sh restore "<dump dir>"`; `SOURCE_STOPPED=1 scripts/migrate/pocket-id.sh verify "<dump dir>"` while isolated. If the capture was missed, start the original again and begin at step 1.
3. After isolated verify, uncomment `egress-internet.yaml` in `kubernetes/apps/pocket-id/app/kustomization.yaml` for MaxMind.
4. Move `pocket-id.local.elmurphy.com` to `10.77.20.30`; check discovery/JWKS, passkey login and OIDC before releasing Immich. Browser DNS and Immich's in-cluster issuer must reach the same copy.

### F. Nextcloud and Collabora — one batch, including the cron runner

1. Close editor sessions and pause sync, then stop `nextcloud-cron`, `nextcloud-office` and `nextcloud`; keep `nextcloud-postgres` running and leave source Redis available.
2. `SOURCE_STOPPED=1 scripts/migrate/nextcloud.sh dump "<dump dir>"`. If not yet enabled, admit Nextcloud at cutover with cron and egress still off. Keep the target Nextcloud deployment stopped before switching to writable NFS; do not let an unrestored installation initialise the live dataset. If using preflight, stop its workloads and confirm the target no longer points at rehearsal data.
3. Remove `ro` from `nextcloud-data` and reconcile `infra-configs` before the real dataset is mounted writable. The pod has no `readOnly` flag on `/var/www/html/data`. Check the mount and squashed ownership; the app must write to start.
4. `scripts/migrate/nextcloud.sh restore "<dump dir>"` starts Nextcloud on exit, including on failure; if restore fails, stop the copy before diagnosing. `SOURCE_STOPPED=1 scripts/migrate/nextcloud.sh verify "<dump dir>"` while egress and cron are still off, including the Collabora check. Cold verify still reads the running source database.
5. After isolated verify, uncomment `cron.yaml` and `egress-internet.yaml` together in `kubernetes/apps/nextcloud/app/kustomization.yaml`.
6. Move `nextcloud.local.elmurphy.com`, `owncloud.local.elmurphy.com` and `office.local.elmurphy.com` together to `10.77.20.30`; check editor save, sync and the last cron run before resuming clients.

### G. Immich — Pocket-ID must have moved first or move in the same window

1. Stop `immich` and `immich-ml`; keep `immich-postgres` running.
2. `SOURCE_STOPPED=1 scripts/migrate/immich.sh dump "<dump dir>"`. `scripts/migrate/immich.sh restore "<dump dir>"`; like `cache`, it refuses while an `egress-internet` policy is applied.
3. `SOURCE_STOPPED=1 scripts/migrate/immich.sh cache "<dump dir>"` while egress is off; it refuses with the policy applied. Then `SOURCE_STOPPED=1 scripts/migrate/immich.sh verify "<dump dir>"`, API worker only, photos read-only and neither pod on the internet. Without a sample the path check uses the whole mounted export, not file checks through the Gateway.
4. Remove `ro` from `immich-photos`; reconcile `infra-configs` first. In `kubernetes/apps/immich/app/app.yaml`, remove `readOnly: true` at `/usr/src/app/upload` and the `IMMICH_WORKERS_INCLUDE` and `IMMICH_IGNORE_MOUNT_CHECK_ERRORS` entries. Raise server `resources.requests.memory` for both workers (about 874 MiB observed on the original) and prove the remount.
5. After isolated verify, with the holds removed, uncomment `egress-internet.yaml` in `kubernetes/apps/immich/app/kustomization.yaml`.
6. Move `immich.local.elmurphy.com` to `10.77.20.30`; check browser/mobile OAuth, upload and job output.

### H. Jellyfin — before the arrs' media routes

1. Stop `jellyfin`.
2. `SOURCE_STOPPED=1 scripts/migrate/jellyfin.sh dump "<dump dir>"`; `HOLD_TASKS=0 scripts/migrate/jellyfin.sh restore "<dump dir>"`; `SOURCE_STOPPED=1 HOLD_TASKS=0 scripts/migrate/jellyfin.sh verify "<dump dir>"`. This restores the dumped scheduled triggers. Keep media read-only and egress off for either task mode; without a sample the verifier requires every dumped library path, not sample stream parity.
3. Remove `ro` from `jellyfin-media` and reconcile `infra-configs`. In `kubernetes/apps/jellyfin/app/app.yaml`, remove `readOnly: true` from both the `/data/media` mount and its `persistentVolumeClaim`; keep both music flags. Check the remount. Verify the client address/trusted proxy design and agree deletion safety before exposing a writable library.
4. After isolated verify, uncomment `egress-internet.yaml` in `kubernetes/apps/jellyfin/app/kustomization.yaml`.
5. Move `jellyfin.local.elmurphy.com` to `10.77.20.31`; check login and playback. Hardware transcoding needs the separate iGPU gate below.

### I. Plex and Tautulli — isolated first, Plex before Tautulli's route

1. Stop `tautulli` before `plex`; Tautulli's script only requires Tautulli exited, but both move together because it tracks Plex.
2. `SOURCE_STOPPED=1 scripts/migrate/plex.sh dump "<dump dir>"`; `HOLD_SCANS=0 scripts/migrate/plex.sh restore "<dump dir>"`; `SOURCE_STOPPED=1 HOLD_SCANS=0 scripts/migrate/plex.sh verify "<dump dir>"`. Keep Plex's mounts read-only. Restore refuses with cutover egress applied.
3. `SOURCE_STOPPED=1 scripts/migrate/tautulli.sh dump "<dump dir>"`; `scripts/migrate/tautulli.sh restore "<dump dir>"`; `SOURCE_STOPPED=1 scripts/migrate/tautulli.sh verify "<dump dir>"` with Plex link and internet still off. Tautulli restore refuses with an `egress-internet` policy applied; it does not look at the route file, so confirm that is absent.
4. After Plex's isolated verify, uncomment `egress-internet.yaml` in `kubernetes/apps/plex/app/kustomization.yaml`. Move `plex.local.elmurphy.com` to `10.77.20.31` and check Plex login and playback before opening its caller's route.
5. After Tautulli's isolated verify and Plex cutover, uncomment `routes.yaml` in `kubernetes/apps/tautulli/app/kustomization.yaml`; reconcile. `SOURCE_STOPPED=1 VERIFY_ROUTES=1 scripts/migrate/tautulli.sh verify "<dump dir>"` checks its Plex path.
6. After the route check, uncomment `egress-internet.yaml` in `kubernetes/apps/tautulli/app/kustomization.yaml`. Move `tautulli.local.elmurphy.com` to `10.77.20.30`; check login and live session tracking. Treat the two DNS changes as one rollback unit.

**Unproven, separately approved iGPU gate.** Before promising hardware transcoding, prepare the Intel device plugin, workload device allocations and group access; no working prod patch is established. With the outage agreed, shut down docker-host VM 102, remove its recorded whole-device assignment, and move it to VM 200 following the Talos README. The device cannot serve both VMs. Do not do this during a cold dump or verify that needs the source host. Verify driver binding, allocations and controlled transcodes for Jellyfin and Plex; Plex downloads drivers again when hardware transcoding is enabled.

### J. Arrs, Recyclarr and downloads — one batch; Plex and Jellyfin already cut over

1. Stop `recyclarr`, then `radarr`, `sonarr`, `lidarr` and `prowlarr`, then `qbitwebui`, `qbittorrent` and `sabnzbd`. A caller can archive or remove finished jobs even with the client paused and the export read-only. Downloads and Recyclarr depend on `arrs` in Flux and use its namespace; keep all qbitwebui backend paths in the base policy.
2. `SOURCE_STOPPED=1 scripts/migrate/arrs.sh dump "<dump dir>"`; `SOURCE_STOPPED=1 scripts/migrate/recyclarr.sh dump "<dump dir>"`; `SOURCE_STOPPED=1 scripts/migrate/downloads.sh dump "<dump dir>"`. Use three distinct directories; never pair a client dump older than the arr dump.
3. Confirm both route files, all three egress files and the peers file are off. `scripts/migrate/arrs.sh restore "<dump dir>"`; `scripts/migrate/recyclarr.sh restore "<dump dir>"`; `HOLD_TORRENTS=0 scripts/migrate/downloads.sh restore "<dump dir>"`. Torrents restore as dumped; mounts stay read-only and SABnzbd paused. Arrs restore refuses on any `egress-internet` policy in `arrs`; downloads restore refuses on its own egress or peers resources. It does not guard the client routes; check them explicitly before any restore.
4. `SOURCE_STOPPED=1 scripts/migrate/arrs.sh verify "<dump dir>"`; `SOURCE_STOPPED=1 HOLD_TORRENTS=0 scripts/migrate/downloads.sh verify "<dump dir>"`; `SOURCE_STOPPED=1 scripts/migrate/recyclarr.sh verify "<dump dir>"`. Keep both client paths closed from each of the three arr callers. Recyclarr's preview writes job history on the copy; schedule its active 04:00 Melbourne sync risk into the window. ESO supplies prod keys.
5. Uncomment `routes.yaml` only in `kubernetes/apps/downloads/app/kustomization.yaml`; reconcile. `SOURCE_STOPPED=1 HOLD_TORRENTS=0 VERIFY_ROUTES=1 scripts/migrate/downloads.sh verify "<dump dir>"`. From the moment the route opens, arrs can write client history. A strict-check difference now needs diagnosis against step J.4; it is not a waived check. Route closure cannot undo a write.
6. Uncomment `routes.yaml` in `kubernetes/apps/arrs/app/kustomization.yaml`; reconcile. `SOURCE_STOPPED=1 VERIFY_ROUTES=1 scripts/migrate/arrs.sh verify "<dump dir>"` checks Radarr/Sonarr to Plex and Jellyfin. Keep arrs egress off until this passes; the Plex check refuses without confirmed isolation.
7. Remove `ro` on `arrs-media`, `arrs-music`, `downloads-torrents` and `downloads-usenet`; reconcile `infra-configs` before remount. Remove `readOnly: true` at `/data` in `kubernetes/apps/arrs/app/radarr.yaml`, `kubernetes/apps/arrs/app/sonarr.yaml` and `kubernetes/apps/arrs/app/lidarr.yaml`, and at `/music` in the Lidarr file. Remove `readOnly: true` at `/data/torrents` in `kubernetes/apps/downloads/app/qbittorrent.yaml` and `kubernetes/apps/downloads/app/qbitwebui.yaml`, and at `/data/usenet` in `kubernetes/apps/downloads/app/sabnzbd.yaml`; remove `--pause` from SABnzbd's exec line in that file.
8. After isolated and route verifies, uncomment `egress-internet.yaml` in `kubernetes/apps/arrs/app/kustomization.yaml`; uncomment `egress-internet.yaml` in `kubernetes/apps/recyclarr/app/kustomization.yaml`; uncomment `egress-internet.yaml` and `peers.yaml` in `kubernetes/apps/downloads/app/kustomization.yaml`. Do not apply egress or peers with an original running. Verify the mounted flags and the peers Service address.
9. Move the router forward (TCP **and** UDP 25565) to `10.77.20.32`. Move `radarr.local.elmurphy.com`, `sonarr.local.elmurphy.com`, `lidarr.local.elmurphy.com`, `prowlarr.local.elmurphy.com`, `qbittorrent.local.elmurphy.com`, `sabnzbd.local.elmurphy.com` and `qbitwebui.local.elmurphy.com` to `10.77.20.30`. Recyclarr has no DNS. Check a controlled download, seed, import/hardlink, qbitwebui and notifications; remeasure memory.

### K. Seerr — after Plex and the arrs

1. Stop `seerr`. Do not cross 05:00 Melbourne between unheld restore and opening the routes: the availability job can rewrite requests and seasons without its backends.
2. `SOURCE_STOPPED=1 scripts/migrate/seerr.sh dump "<dump dir>"`; `HOLD_AVAILABILITY=0 scripts/migrate/seerr.sh restore "<dump dir>"`; `SOURCE_STOPPED=1 HOLD_AVAILABILITY=0 scripts/migrate/seerr.sh verify "<dump dir>"` with routes and egress off.
3. Uncomment `routes.yaml` in `kubernetes/apps/seerr/app/kustomization.yaml`; reconcile. `SOURCE_STOPPED=1 HOLD_AVAILABILITY=0 VERIFY_ROUTES=1 scripts/migrate/seerr.sh verify "<dump dir>"` for Plex, Radarr and Sonarr. Run promptly: Seerr and Plex state can change within minutes. The isolated check is the parity evidence; do not waive any route-check failure.
4. After the route check, uncomment `egress-internet.yaml` in `kubernetes/apps/seerr/app/kustomization.yaml`. Move `seerr.local.elmurphy.com` to `10.77.20.30`; check login and a controlled request.

### L. Pinchflat

1. Plan a window clear of 01:00 and 02:00 UTC; stop `pinchflat`. With the job hold off and the export still read-only, retention can clear paths for files it could not delete, and due jobs retry without internet.
2. `SOURCE_STOPPED=1 scripts/migrate/pinchflat.sh dump "<dump dir>"`; `HOLD_JOBS=0 scripts/migrate/pinchflat.sh restore "<dump dir>"`; `SOURCE_STOPPED=1 HOLD_JOBS=0 scripts/migrate/pinchflat.sh verify "<dump dir>"` while isolated. Restore refuses with cutover egress applied.
3. After isolated verify, remove `ro` from `pinchflat-downloads`, remove `readOnly: true` at `/downloads` in `kubernetes/apps/pinchflat/app/app.yaml`, and uncomment `egress-internet.yaml` in `kubernetes/apps/pinchflat/app/kustomization.yaml` in the coordinated activation; ensure `infra-configs` reconciles before remount. Plex and Jellyfin read the same tree through their own mounts; do not change them for Pinchflat.
4. Move `pinchflat.local.elmurphy.com` to `10.77.20.30` only behind the approved source allow-list. Check a controlled download and retention.

## 4. Rollback

**Unproven.** Simple rollback means the original still represents the authoritative data and no copy-side changes that must be kept, shared writes or outside actions have occurred. Treat the first enabling step below as a **decision gate**, not as proof a write happened. Some restored copies can already change state before DNS moves. Protect against direct Gateway traffic throughout.

1. Freeze client writes and automation, record what was exposed or written, close the moved copies' ingress and cutover policies and scale down the workloads listed below. Do not remove an enabled app from the prod list. Reconcile reviewed changes so Flux cannot restart copies, and confirm they are stopped and no callers remain. Close downstream cutover routes first if rolling back a callee serving one.
2. Restore previous LAN DNS for the whole affected batch, and any router forwards, after the copies are down. Keep or reinstate read-only guards before any later Kubernetes restart; reconcile restored `ro` options before remounting. Preserve dumps and diagnostics privately.
3. If no state must be recovered, check the original's databases are still available, start the stopped original containers in dependency order, then verify health and old DNS before resuming clients. If anything wrote shared data, took authoritative writes or acted externally, keep the affected writers stopped while deciding whether to reconcile new state or recover a coordinated checkpoint. A destructive restore needs an explicit data-loss decision. No reverse migration is scripted or proven; reversing DNS or policy cannot reverse a write or an external action.

| Batch | Undo before restarting the original (unproven) | Earliest step that can preclude a simple restart |
| --- | --- | --- |
| Miniflux | Scale down Miniflux copy, close egress and restore Miniflux DNS. Leave the source DB running. | A.3 feed fetching; A.4 client writes. |
| Wallabag | Scale down Wallabag copy, close egress and restore Wallabag DNS. Leave source MariaDB running. | B.3 external fetching possible; B.4 client writes. |
| CouchDB | Quiet LiveSync clients, scale down CouchDB, close egress and restore CouchDB DNS. | C.3 if egress is enabled and used; C.4 permits LiveSync revisions. |
| Audiobookshelf | Scale down Audiobookshelf, close egress, restore its DNS; keep `/data/audiobooks` read-only. | D.3 metadata fetch; D.4 client playback/progress writes. |
| Pocket-ID | Scale down Pocket-ID, close egress and restore its DNS. If Immich is live, freeze or roll back it first; bring Pocket-ID back before Immich. | E.3 MaxMind access; E.4 login, session or credential changes. |
| Nextcloud and Office | Pause all clients, close cron and egress, stop cron/Office then Nextcloud, restore all three DNS records. Reinstate `ro` on `nextcloud-data` before any target restart on the shared export. Bring original Nextcloud back before Office and cron. | F.3 if a pod remounts there; no later than F.4 when Nextcloud starts and writes to the shared directory, before DNS. |
| Immich | Stop server and ML, close egress, restore Immich DNS; restore `ro`, mount flag and both API-only env holds. Confirm matching Pocket-ID on the original side before restarting Immich. | G.4 starts the job worker and permits writes on photos, before DNS. |
| Jellyfin | Close live callers and egress; scale down Jellyfin, restore its DNS; restore media PV `ro` and both media pod flags. Keep music read-only. Before another rehearsal restore held tasks. | H.2 re-enables scheduled copy-state changes; H.3 permits shared media writes/deletes before DNS. |
| Plex and Tautulli | Stop Tautulli first; close caller routes and both egress policies, stop Plex, restore both DNS records. Keep Plex mounts read-only. If moved, stop target GPU users, move the saved device assignment back before starting VM 102, and verify the original's hardware path. Start Plex before Tautulli. | I.2 unholds Plex scan and maintenance; I.4 exposes the copied Plex identity externally; I.5 permits Tautulli tracking. |
| Arrs, Recyclarr and downloads | Stop Recyclarr and arr callers first, then qbitwebui and both clients. Close both route files, all three egress files and peers; restore all seven DNS records and TCP/UDP 25565 to docker-host. Restore the four PV `ro` options, all held pod flags and `--pause` before a target restart; use held torrent state for another rehearsal. Start clients before arrs, then Recyclarr; start qbitwebui after its backends. | J.4 writes Recyclarr preview history on the copy; decide whether copy-local drift matters. J.5 can mutate client state even on read-only mounts; J.7 enables shared writes and J.8 outside actions. |
| Seerr | Scale down Seerr and close its route and egress, then restore Seerr DNS. Keep backends healthy before starting the original; do not start it against unintended target backends. | K.2 unholds the availability job; K.3 enables backend interaction even before DNS, K.4 allows outside egress and client requests. |
| Pinchflat | Scale down Pinchflat, close egress, restore its DNS and restore `ro` plus the `/downloads` flag before any copy restart. Rehearse again with jobs held. | L.2 unholds jobs and retention; L.3 enables shared writes and outside downloads. |

## 5. Not proven anywhere

No app has run on prod. Real cold runs on the stopped originals, prod NFS and trusted TLS/LAN access, and live prod activation through Flux remain unproven. Dev route windows or credential-free egress probes are not proof of normal app behaviour with routes and egress on together. Dev Flux apply and prune with the real pod running were rehearsed for CouchDB and Wallabag only: public probes opened, the private stand-in stayed closed, restore refused while open, and isolated verify passed again after pruning without restarting. This proves the dev policy switch, not prod activation or app-native outbound behaviour.

| App | Unproven or open |
| --- | --- |
| Miniflux | Human login; actual feed fetching with target egress. |
| Wallabag | Human login and successful fetch with target egress; restricted, read-only-root workload not achieved. |
| CouchDB | Real LiveSync client; prod CORS and long-poll behaviour; cold archive reader against a real stopped original. |
| Audiobookshelf | Full library and playback/resume from a real client. |
| Pocket-ID | Passkey login, complete OIDC round trip and live MaxMind update. |
| Beszel | Keep/drop, Talos agent coverage, deployment, live route and OIDC. |
| Nextcloud | Browser login, desktop/mobile sync, sustained cron, upgrade, real NFS and upload larger than 1.25 GiB. |
| Collabora | Browser editing and saving, multiuser load, Landlock on the prod kernel and amd64. |
| Immich | Browser/mobile OAuth round trip, uploads, full library, cold model-cache seed, actual job outputs (thumbnails, transcodes, face detection, nightly jobs and backups) and amd64. |
| Jellyfin | Full-library no-sample verify, scan, client login/playback, hardware transcode, real NFS remount and client deletion; real client-address handling. |
| Plex | Sign-in and client playback, any transcode, library scan, nightly maintenance, live internet registration/remote access, normal operation with bare-name callers, full library and amd64. |
| Tautulli | Browser login and live Plex session tracking; normal operation with routes and internet. |
| Radarr, Sonarr, Lidarr, Prowlarr | Browser login, search, grab, import, rename and shared library writes, live client workflow, media/webhook notifications, real Seerr requests, full library and amd64. |
| Recyclarr | A sync that changes something, guide refresh by the real app, scheduled 04:00 run, prod Git/1Password and amd64. |
| qBittorrent, SABnzbd, qbitwebui | Real download/seeding, arr import with its hardlink inside the arrs' whole-export mount (a link across two mounts fails), file manager writes, internet peer port and real peer source addresses, browser session, full folders and amd64. |
| Seerr | Plex login, actual Radarr/Sonarr request, availability job transition and routes combined with egress. |
| Pinchflat | Real indexing, downloading and NFS writes as 1215, retention, a night with jobs unheld, working JavaScript runtime for `yt-dlp`, browser session, full export and amd64. |
