# Kubernetes migration brief

<!-- markdownlint-disable MD013 -->

Working record for moving the docker-host workload to Talos Kubernetes. The
parent coordinator owns this file. Delete it when the migration is merged and
the runbook has replaced it.

## Checkout and continuation

- Worktree `/Users/michael/dev/home-infra-k8s`, branch `feat/kubernetes-migration`, base `915d46df` (`origin/main`, 2026-12-03).
- The main checkout `/Users/michael/dev/home-infra` has an untracked `docs/simplification-plan.md` that belongs to the user. Do not touch that checkout.
- Earlier attempts: `kubernetes/` and `talos/` were built in June 2026 (PRs 1539 to 1557) and retired in `b9a2d285`. `origin/feat/talos-live-proof` (PR 2005, open) holds a 3 GiB proof VM (VMID 120, stopped) and about 78,000 lines of evidence. Both are reference only. Their ceremony is not a model to copy.

## Scope and acceptance

Objective, in the user's words (2026-12-03): "migrate the entire home lab over
to Kubernetes", "We keep Proxmox base", "We keep TrueNAS offering ZFS
management and storage", "We move Docker host and any related other VMs into
Kubernetes directly", "Get everything running on a Kubernetes cluster using
Talos Linux", "Ideally, we want to use Flux CD", "Use Cilium", "one password
for password management via external secrets".

Acceptance, per service: deployed by Flux from this branch, running on the
cluster, tested end to end against the docker-host original ("one-to-one"),
with the command and its output recorded in the status table below.

Authority limits, in the user's words: "don't turn anything off Docker host.
Don't touch the existing config. That needs to stay up and running in parallel
to what we do on Kubernetes." Roll-out happens only "Once everything's finally
proven, tested, and working".

Parent's reading of those limits (not the user's words):

- docker-host, its containers, volumes and Compose files are read-only until cutover. SSH there is for reading and for copying data off.
- Proxmox, TrueNAS and the router get additive changes only (a new VM, an added NFS allowed host, an added firewall rule), each one recorded here first.
- Cutover (stopping Compose stacks, moving the iGPU, repointing DNS) needs the user's go-ahead at that point.

## Measured constraints (2026-12-03, read-only probes)

| Fact | Value |
| --- | --- |
| Proxmox host | i7-14700, 28 threads, one 32 GB DIMM, PVE 9.2.21, kernel 7.0.14-24-pve |
| Host memory | 3.9 GiB available. ARC 3.0 GiB (floor 1.0 GiB). zram swap 3.7 GiB |
| VM 101 truenas | 10 GiB, HBA passthrough, so its memory is pinned |
| VM 102 docker-host | 10 GiB, iGPU `0000:00:02.0` passthrough (whole device, `vfio-pci`), so its memory is pinned. Guest uses 4.1 GiB plus 2.7 GiB swap |
| VM 111 unifi-controller | Running (up 2.9 days), 2.0 GiB resident. The README says it is normally stopped |
| VM 120 talos-proof | Stopped. User-mode networking and guard units from the earlier proof. Leave alone |
| Storage | `rpool` 815 GiB free. Docker volumes total 23 GiB |
| Workload | 34 containers in 14 Compose projects, all healthy |
| iGPU | UHD 770, `sriov_totalvfs` 7, bound to `vfio-pci` for VM 102 |
| Laptop reach | On MGMT and DFLT. Router allows MGMT to docker-host on 443 only. `ssh mm@docker-host` and `ssh root@proxmox` work over the tailnet (Proxmox needs a Tailscale SSH check approval) |
| 1Password | `xportal` account. Vault `kubernetes` (10 items, including a service-account token and a Cloudflare credential). Vault `homelab` (3 items) |
| GitHub | Repo is public. Push works over SSH as `mich-murphy` |
| Laptop | M5 Pro, 64 GB, OrbStack Docker (arm64) |

**The host cannot run a second full copy of the workload.** A cluster VM large
enough for all 34 containers does not fit beside docker-host and TrueNAS in
32 GB. This is the open decision for the user (see Next action).

## Plan

1. **Dev cluster on the laptop** (Talos in Docker): the whole Flux tree, every app, synthetic data. Proves manifests, Cilium, Gateway, External Secrets and Flux ordering without touching the lab.
2. **Prod cluster VM on Proxmox**, sized to what the host can give. Platform proven on the real network, TLS and NFS.
3. **One service at a time on prod**: copy its data, deploy, test against the original, record evidence. Scale to zero afterwards if memory requires it.
4. **Cutover** with the user's go-ahead: final data sync, iGPU and memory move from docker-host, DNS and firewall repoint.
5. **Cleanup PR** after soak: remove `docker/`, the docker-host role and VM.

### Parallel-run hazards (must be designed for, not discovered)

A restored copy of a service shares its identity with the original. Until
cutover, the Kubernetes copy of these must not reach the internet or write to
shared data:

- qBittorrent and SABnzbd: a second client on the same private-tracker passkey risks a ban. Start paused, with egress denied.
- Radarr, Sonarr, Lidarr, Prowlarr, Seerr, Pinchflat, Recyclarr: a second copy would grab, rename and import on the same library.
- Plex, Tautulli: same server identity at plex.tv.
- Nextcloud, Immich: two writers on the same NFS dataset and separate databases would diverge.
- Pocket-ID: same issuer URL. Safe if only reached through the test gateway address.

## Ownership and work

- Parent: requirements acceptance, this brief, all commits, all live changes to Proxmox, TrueNAS, the router and 1Password.
- Workers (Sonnet). None may commit, push, or edit outside its owned paths.

| ID | Objective | Owned paths | Status |
| --- | --- | --- | --- |
| W1 | Platform facts and version pins, cited | `docs/kubernetes/platform-decisions.md` | completed, accepted as research (its Unverified list stands) |
| W2 | Per-service inventory and test plan | `docs/kubernetes/service-inventory.md` | completed, accepted. Its test plans are untested proposals |
| W3 | Local Talos-in-Docker and Cilium spike | scratchpad only | completed, accepted. Parent rechecked the live dev cluster |
| W4 | Flux tree and platform layer, proven on the dev cluster | `kubernetes/`, `scripts/dev-cluster.sh`, `scripts/dev-cluster/`, `.gitignore` | completed, accepted for dev. Parent reran validation and evidence E and F on the final cluster. The prod overlay is validated offline only |
| W5 | Talos machine config and prod VM runbook, offline only | `talos/` | completed, accepted. Parent reran schematic ID, ISO HEAD, shellcheck, generate and validate; committed in `8ec3f43e`. Nothing run on a real node |
| W6 | Miniflux on dev as the app exemplar, with a repeatable dump, restore and verify script | `kubernetes/apps/`, `kubernetes/clusters/`, `kubernetes/infrastructure/configs/dev/secret-store.yaml`, `kubernetes/README.md`, `scripts/migrate/`, `scripts/dev-cluster/validate.sh` | completed, accepted for dev. Parent reran validation, shellcheck as CI runs it, `verify` (18 checks, exit 0), `dump` against the live source (counts identical to the first dump), and the network-policy denials. Nothing run on prod |
| W7 | CI gate, prek hook and Renovate coverage for `kubernetes/` and `talos/` | `flake.nix`, `prek.toml`, `.github/workflows/kubernetes.yaml`, `.github/workflows/_quality-gate.yaml`, `renovate.json` | completed, accepted. Parent reran validate through the flake package, actionlint, shellcheck, the Renovate validator and `nix flake check --no-build`. Not yet run on GitHub. Renovate automerge behaviour is unverified (needs a token-backed lookup) |
| W8 | Wallabag (app, MariaDB, Redis) on dev, with dump, restore and verify | `kubernetes/apps/wallabag/`, `scripts/migrate/wallabag.sh`, lines keyed `wallabag/` in the dev `secret-store.yaml` | completed, accepted for dev after one correction. Parent reran a fresh `dump`, `restore` and `verify` (29 checks, exit 0) on the first result, and after the correction reran `restore` (with the fixed suspend helper), `verify`, shellcheck, validation, the live capability set and the network-policy denials. Nothing run on prod |
| W9 | CouchDB (Obsidian LiveSync) on dev, with dump, restore and verify, CORS and long-lived requests through the Gateway | `kubernetes/apps/couchdb/`, `scripts/migrate/couchdb.sh`, lines keyed `couchdb/` in the dev `secret-store.yaml` | completed, accepted for dev. Parent reran shellcheck as CI runs it, validation, `verify` (39 checks, exit 0) and the network-policy denials, and scanned the worker's transcript: no non-GET request and no replication ever targeted the source. Nothing run on prod |
| W10 | Audiobookshelf on dev, with dump, restore and verify; library on the static `audiobooks` volume, mounted read-only until cutover | `kubernetes/apps/audiobookshelf/`, `scripts/migrate/audiobookshelf.sh`, lines keyed `audiobookshelf/` in the dev `secret-store.yaml` (none needed: the app has no secret) | completed, accepted for dev after one steer (tar uploads) and three parent fixes to the script (see corrections below). Parent reran shellcheck, validation, `restore`, `sample`, `verify` (100 checks, exit 0, with both `sqlite3` builds), a tampered restore (`verify` exit 1, 5 checks), a clean restore, `verify` right after a pod delete, the network-policy denials, and scanned the worker's transcript and docker-host's `/tmp`: nothing was written on the source. Nothing run on prod |
| W11 | Pocket-ID on dev, with dump, restore and verify; same issuer, keys and `ENCRYPTION_KEY` as the original | `kubernetes/apps/pocket-id/`, `scripts/migrate/pocket-id.sh`, lines keyed `pocket-id/` in the dev `secret-store.yaml` | completed, accepted for dev after two corrections. Parent reran shellcheck, validation, a fresh `dump`, a restore of a copy with one real `users` column changed (`verify` exit 1, failing only `db.sha.users`), a clean restore and `verify` (73 checks, exit 0), the network-policy denials, and scanned the worker's transcript and docker-host's `/tmp`: nothing was written on the source. Nothing run on prod |
| W12 | Seerr on dev, with dump, restore and verify; no route to Plex, Radarr or Sonarr until cutover | `kubernetes/apps/seerr/`, `scripts/migrate/seerr.sh` | dispatched 2026-12-04 |
| W13 | Tautulli on dev, with dump, restore and verify; no route to Plex until cutover | `kubernetes/apps/tautulli/`, `scripts/migrate/tautulli.sh` | dispatched 2026-12-04 |

Shared files for W8 and W9 are parent-owned: `kubernetes/apps/kustomization.yaml` (both apps already listed, with stub directories), `scripts/migrate/lib.sh` (the parent moved `gw_setup` and `gw_curl` there from `miniflux.sh`; `verify` re-passed 18 checks afterwards) and `kubernetes/README.md`. Both workers sync the same dev cluster, so each judges only its own Flux Kustomization.

The flake's pinned nixpkgs ships talosctl 1.13.11, flux 2.9.5 and helm 3.20.2, which are older than the cluster pins, so workers use `nix shell nixpkgs#<tool>` (talosctl 1.14.7, flux 2.10.0, helm 4.3.2). Bumping `flake.lock` is its own change and is not assigned; until then CI cannot validate `talos/`.

## Material decisions and corrections

Accepted by the parent on 2026-12-03. Sources are in `docs/kubernetes/platform-decisions.md`; "dev" means W3's run, rechecked by the parent with `kubectl`.

| Component | Pin | Evidence |
| --- | --- | --- |
| Talos / Kubernetes | v1.14.7 / v1.37.1 | dev node Ready |
| Cilium | 1.20.5, kube-proxy replacement, Gateway API, L2 announcements, one operator replica | dev: Gateway programmed, HTTPRoute answered 200. Open issue cilium#50179 did not reproduce on dev (arm64); recheck on prod |
| Gateway API CRDs | v1.6.3, standard channel | dev |
| Flux | Flux Operator v0.64.0 `FluxInstance`, Flux 2.10.1 | dev: reconciles the working tree from an OCI artifact; Flux adopted the Helm-installed Cilium release (history 1 to 2, agent pod not replaced). The prod `GitRepository` sync has not run |
| External Secrets | 2.15.0. Prod `onepasswordSDK`, dev `fake`, both a `ClusterSecretStore` named `secrets` | dev: ExternalSecret synced. The 1Password path is unproven |
| cert-manager | v1.21.3. Prod Cloudflare DNS-01, dev self-signed CA, both a `ClusterIssuer` named `local-issuer` | dev: wildcard certificate Ready. Let's Encrypt issuance is unproven |
| Ingress | Gateways `internal` and `media` in namespace `gateway`, HTTP redirects to HTTPS | dev: both Programmed, TLS verified against the dev CA, 301 on HTTP |
| App state | local-path-provisioner v0.0.38, default StorageClass | dev: PVC bound and written. The Talos user volume is unproven |
| Databases | Plain StatefulSets with dump CronJobs, no operator | decision only |

The earlier handover's rule "Do NOT bump Cilium to 1.19.x" is stale: cilium#46010 was fixed in 1.19.5.

Corrections made to workers:

- W3 hung for 8 minutes on a duplicate `allowSchedulingOnControlPlanes` patch. Steer sent, parent ended the hung process, uptake observed (patch removed, `KubeNodeConfig` form used), result verified on the live cluster.
- W4 spent 32 minutes on upstream research with no files and no cluster. Steer sent to build in thin slices proven on the live cluster; acknowledged; uptake observed and the result verified by the parent.
- W8 kept all seven Compose capabilities on the wallabag app container without testing which are needed, and set the MariaDB memory request (128Mi) below its measured working set (131 MiB). Correction sent 2026-12-03: find the minimal capability set with a recorded failure for each one kept, try a read-only root filesystem, and size requests from the kubelet summary API. Uptake verified by the parent on the live cluster: four capabilities, requests 144Mi, 40Mi and 8Mi.
- W8 and W9 both failed at first dispatch on a usage-limit error before any tool call. Resumed with the same prompts; both then started.
- `flux_suspend` in `scripts/migrate/lib.sh` does not hold. Observed 2026-12-03 during W8's capability tests: the parent `apps` Kustomization re-applied `wallabag/ks.yaml`, removed the `spec.suspend` field that `kubectl patch` had set, and Flux reverted W8's Deployment patch on a 57-second-old pod. A restore could be un-suspended the same way mid-run. The Flux docs give `kubectl patch … --field-manager=flux-client-side-apply` as the supported form (<https://fluxcd.io/flux/components/kustomize/kustomizations/>, "Suspending and resuming"). Fixed by the parent in `lib.sh` and proven on dev: miniflux patched with that field manager stayed suspended through a forced `apps` reconcile, while couchdb patched without it was un-suspended in the same reconcile. Suspending `apps` itself does not hold either, because `flux-system` re-applies it. Two steers sent to W8 (print the live capability list with every result; use the field-manager form); both acknowledged. W8's own field-manager patch then did not take ownership (the field was already `true` from its earlier plain patch, cause unverified) and was stripped again, so the parent set the suspension itself and sent a third steer; W8 re-ran every row under a suspension that held, each with the pod's live capability list printed. The parent's forced `apps` reconcile may have disturbed one of W8's in-flight tests; those rows were among the ones re-run.
- The prek `shellcheck` hook failed (SC1091) on any migrate script checked without `lib.sh` in the same run, so the couchdb commit `48020291` went in with a failing hook that the parent's filter did not stop on. CI was not affected (it checks all scripts together). Fixed with `.shellcheckrc` (`external-sources=true`); every tracked shell script now passes alone and together.
- CouchDB memory request raised from 96Mi to 128Mi (measured working set 100 to 106 MiB). Synced to dev; the live StatefulSet shows 128Mi.
- Uploads into pods (parent test, 2026-12-03): `kubectl exec -i <pod> -- sh -c 'cat >file'` truncates stdin in busybox-based images (busybox 1.37, audiobookshelf, pocket-id: 32 to 196 KiB of 12.7 MB arrived, kubectl 1.33 and 1.37) and is complete in Debian-based ones (postgres, couchdb). `kubectl exec -i <pod> -- tar -C <dir> -xf -` was correct 3 of 3 in all three busybox-based images (42 MB, hashes equal). Cause not investigated. Rule for migrate scripts: upload with tar and check a hash on the volume afterwards. W10's first two audiobookshelf restores left a truncated database this way; W10 diagnosed it and built a port-forward and `nc` workaround; steer sent to use tar instead. Uptake verified by the parent: `restore` and `sample` upload only through tar streams and `restore` compares the database hash on the volume with the dump (it exited 1 when the parent gave it a record that did not match the file).
- Parent fixes to `scripts/migrate/audiobookshelf.sh` after W10's report (2026-12-04):
  - `verify` compared per-table hashes recorded in `summary.txt` at dump time. The system `sqlite3` and the nixpkgs `sqlite3` (both 3.54.0) print the same REAL value differently in `-json` output (`9.9` against `9` in the masked sample), so W10's record (nixpkgs build) failed `sha.mediaProgresses` and `sha.playbackSessions` on the parent's run (system build) although both tables were identical row for row. `verify` now recomputes the expected hashes from the dumped file in the same run, and ties that file to the record by its SHA-256 and by the counts. Passes with both builds. Rule for migrate scripts: never compare a recorded hash of rendered SQLite rows across runs. `pocket-id.sh` records such hashes too; its hashed tables hold no REAL values today (parent count: 0), so it is not affected yet.
  - `verify` died on a `jq` parse error when run right after a restart (W10's open item). Cause seen by the parent: the Gateway answers 503 until the new pod is ready. `verify` now waits for the rollout and retries `/status` until it is the app's JSON.
  - `put_tar` compared only file names on the volume with the tar's list, which would accept a last file that was cut off. It now compares content hashes. Passing on every restore since; not shown failing on a truncated stream.
  - A leftover `need nc` from the removed port-forward workaround is gone.
- W11's wrong-key test patched the Pocket-ID Deployment's `ENCRYPTION_KEY` from `valueFrom` to a literal dummy `value`. Flux could not revert it (`valueFrom … may not be specified when value is not empty`), so resume and sync left the pod crash-looping. The literal was not the real key (hash prefix differs). W11 also found `verify`'s key check passed in that state because it hashed the Secret, not the running process's env. Steer sent: repair the Deployment explicitly, and hash the key from the pod's own environment inside the pod. Uptake verified by the parent: the live env entry is back to `valueFrom`, the Kustomization is Ready, and `verify` has the `encryption-key.running-process` check (passing; not shown failing, because `exec` into a crashed container fails first).
- W11's data negative test was a no-op for `users` (`updated_at + 1` on a column that is NULL in both rows), so it reported the `users` hash as unproven. The parent changed a real column on a laptop copy and `verify` failed on exactly `db.sha.users`.
- W11 sent one request beyond the allowed list to the original (`GET /api/version/current`, unauthenticated, returned 401), and left `verify` output files in the laptop's `/tmp` (removed by the parent; they held hashes, not values, as far as the parent's pattern scan shows).
- W2 printed the Nextcloud Redis password once into its session transcript (`docker inspect` shows `--requirepass` on the command line). It is in no repository file or scratch file (parent grep). The user should rotate it at cutover; Kubernetes will pass it by env, not args.

Design points:

- One Talos node (control plane and worker) on SRV VLAN 20, static address below the DHCP pool (`10.77.20.20`), LoadBalancer addresses `10.77.20.30` to `.39`. No DHCP pool change needed.
- Cilium as CNI with kube-proxy replacement, Gateway API for ingress, L2 announcements for LoadBalancer addresses, CiliumNetworkPolicy default-deny per namespace.
- Flux reads this public repo over HTTPS with no credential. It tracks this branch until merge.
- External Secrets Operator with the 1Password SDK provider (service-account token, no Connect server). One bootstrap secret, created by hand from `op`.
- cert-manager with Cloudflare DNS-01 for `*.local.elmurphy.com`.
- App state on a local-volume provisioner backed by a second virtual disk. Media and bulk data on static NFS volumes to TrueNAS.
- Dropped rather than migrated: Traefik (Gateway replaces it), docker-socket-proxy, Portainer (Flux replaces it). Beszel is undecided: its container stats need a Docker socket, which Talos does not have (unverified).

## Verification and acceptance

Dev cluster (W3, parent-rechecked 2026-12-03): node Ready with no taints; `cilium`, `cilium-envoy`, `cilium-operator` 1/1; GatewayClass accepted; Gateway address from the LB pool, programmed; egress-deny CiliumNetworkPolicy valid, with internet denied and DNS and in-cluster allowed; Flux GitRepository and Kustomization Ready from a public repo with no credential; an amd64-only image ran on the arm64 node.

Measured idle memory on dev: platform pods 1,017 MiB, kubelet node working set 1,417 MiB. The 34 containers use about 4.2 GiB on docker-host today. So the prod node needs roughly 8 GiB to run everything, which exists only after docker-host releases memory at cutover.

Dev platform (W4, parent-rechecked 2026-12-03 after `scripts/dev-cluster.sh down` and `up`, 4m39s): FluxInstance, OCIRepository, 5 Kustomizations and 4 HelmReleases Ready; no pod restarts; `scripts/dev-cluster/validate.sh dev prod` reports 0 invalid, with only the 7 Gateway API CRD documents skipped. Idle node working set with the full platform is about 2.2 GiB (one reading), so a 4 GiB prod node leaves under 2 GiB for apps.

Limits of the dev cluster: the macOS host cannot reach the cluster's LoadBalancer addresses under OrbStack (use `kubectl port-forward` or a pod on the Docker network), there is no iGPU, and L2 announcement to real LAN clients is untested.

Migration order (from W2): miniflux, wallabag, couchdb, audiobookshelf, pocket-id, beszel (if kept), seerr and tautulli, jellyfin, nextcloud, immich, the arrs and recyclarr, plex, then qbittorrent, qbitwebui and sabnzbd at cutover only.

Service status:

| Service | Dev | Prod | Evidence |
| --- | --- | --- | --- |
| miniflux | proven on dev (data parity, not a human login) | not started | `scripts/migrate/miniflux.sh verify` exit 0 on the parent's run, 2026-12-03: Postgres 19 and Miniflux 2.3.6 on both sides; entries 2,222, feeds 33, users 2, categories 8, enclosures 619; feed and entry content hashes and both users' OPML exports equal the original; `/healthcheck`, the login page and the authenticated API answer through the `internal` Gateway with verified TLS. Worker showed `verify` fails (7 checks) after deleting one feed and passes after a second restore, and passes after both pods are deleted. Parent rechecked: app pod reaches only its database and DNS, the database pod and another namespace are denied, internet egress is off. Source containers' `StartedAt` unchanged. Idle working set 35 MiB (database) and 15 MiB (app). Prod needs 1Password item `miniflux` with fields `db-password` and `admin-password` |
| wallabag | proven on dev (data parity, not a human login) | not started | `scripts/migrate/wallabag.sh verify` exit 0 on the parent's run, 2026-12-03: MariaDB 13.1.2 and wallabag 2.6.15 on both sides; all 17 table counts equal the dump-time record (95 entries, 1 user); entry, user, tag and migration hashes equal the live original; `/api/info`, the login page and an authenticated API read (temporary OAuth client on the copy only, removed afterwards) answer through the `internal` Gateway with verified TLS. Worker showed `verify` fails (3 checks) after changing one entry and deleting another, and passes after a second restore and after all pods are deleted. Parent rechecked: app reaches only MariaDB, Redis and DNS; MariaDB, Redis and another namespace are denied; internet egress is off. Source containers' `StartedAt` unchanged. Namespace is Pod Security `baseline`, not `restricted`: the image's s6, nginx and php-fpm masters run as root and the app container keeps CHOWN, SETUID, SETGID and DAC_OVERRIDE (each with a recorded failure without it; FOWNER, KILL and NET_BIND_SERVICE dropped; live `CapPrm` 0xc3). A read-only root filesystem fails (the entrypoint writes `app/config/parameters.yml`). MariaDB and Redis run non-root with read-only root filesystems. Working sets 124 to 131 MiB (MariaDB), 38 to 50 MiB (app), 8 MiB (Redis). Untested: the images-volume archive path (the source volume is empty), whether the image can run non-root. Prod needs 1Password item `wallabag` field `db-password` |
| couchdb | proven on dev (data parity and CORS effect, not a LiveSync client) | not started | `scripts/migrate/couchdb.sh verify` exit 0 on the parent's run, 2026-12-03: CouchDB 3.5.3 and the same server uuid on both sides; `obsidian` 43,281 documents, 0 deleted, 235 conflicted, update sequence 47,127; hashes of every id with its winning revision and of every leaf revision equal the dump-time record, and the live original was still identical to that record; 26 sampled documents and the `_users` document equal by body hash; through the `internal` Gateway with verified TLS: `_up`, 401 unauthenticated, authenticated reads, a 6 MB document and a 15 MB `_bulk_docs` accepted, a 9 MB document rejected by CouchDB (413), and a continuous `_changes` held 101 s with 11 heartbeats. Copy method: read-only `sudo tar` of the `.couch` files with the document list read before and after. Worker showed `verify` fails (7 checks) after deleting one document and passes after a second restore and after a pod delete. Parent rechecked: pod has no internet egress, other namespaces cannot reach 5984. Source `StartedAt` unchanged. Pod Security `restricted`, read-only root filesystem. Prod needs 1Password item `couchdb` field `admin-password`, set to the original's admin password |
| audiobookshelf | proven on dev (database, covers, API and a 7-book sample; not playback in a client, and not the full library) | not started | `scripts/migrate/audiobookshelf.sh verify` exit 0 with 100 checks on the parent's run, 2026-12-04: version 2.38.0 on both sides and the Compose image digest; the live database `/config/absdatabase.sqlite` (12.7 MB, copied with a read-only `sudo cat`, size and mtime equal before and after, no journal file, `integrity_check` ok); counts and content hashes of every table equal the dumped file (114 books, 114 library items, 1 user, 35 progress rows, 258 playback sessions); the only table that differs is `sessions`, where the app deletes expired rows at start-up and the unexpired rows hash equal; 209 metadata files (covers, author images, backups) and 15 migration files copied with content hashes checked on the volume; through the Gateway: `/ping`, `/status`, login page, websocket upgrade 101, an authenticated library read (token signed locally from the copy's own secret, never printed) and 401 without it; for each of the 7 smallest books (287 MiB, dev only), one audio file whole and by HTTP Range, hashes equal to the source file on the NFS export. Negative tests: one changed title and one deleted progress row fail 5 checks (parent); one changed byte in a sample file fails that book's two hash checks only (worker). Passes right after a pod delete. Parent rechecked: no internet egress by IP or name, another namespace cannot reach the Service, the library mount and the root filesystem refuse writes, uid 1000. Pod Security `restricted`, all capabilities dropped. Deviation from Compose: `PORT=8080` (no `NET_BIND_SERVICE`); the Service still exposes 80. Working set 43 MiB idle after 4 minutes, 115 MiB peak after start (worker); request 128Mi; the 1Gi limit is a margin, not measured under a library scan. OIDC is not configured on the original (local auth only), so no Pocket-ID dependency. Not copied: `/metadata/cache`, logs, and the stale June database under `/metadata`. Untested: prod NFS ownership and squash, a scan of the full library, what the app does with a read-only library, whether `fsGroup` and the `/tmp` emptyDir are needed. Cutover switches: the `readOnly` line on the library mount in `app.yaml`, and `egress-internet.yaml`. No 1Password item needed |
| pocket-id | proven on dev (data, keys and discovery parity; not a passkey login or an OIDC round trip) | not started | `scripts/migrate/pocket-id.sh verify` exit 0 on the parent's run, 2026-12-03: image and binary 2.19.3 on both sides; `ENCRYPTION_KEY` hash equal to the source in the Secret and in the running process's environment (hashed in the pod, never printed); OIDC discovery equal field by field including `issuer`; JWKS key id and key material equal; `integrity_check` ok; counts and content hashes of the 16 stable tables equal the dump-time record (2 users, 3 passkeys, 4 OIDC clients, 4 `kv` rows); `/healthz` 204 as on the original, login page 200, unauthenticated API 401, and one authenticated read through a one-time access token created on the copy only. Copy method: one read-only `sudo tar` of the database, `-wal` and `-shm` with size, mtime and checksum equal before and after. `restore` clears the original's actor-host row on the laptop copy, otherwise the copy exits with "already one instance running". Worker showed a wrong key makes the app exit at start-up (`failed to decrypt key`) and `verify` passes after a pod delete. Parent rechecked: no internet egress by IP or name, another namespace cannot reach 1411. Pod Security `restricted`, runs directly as 1000:1000, read-only root filesystem, all capabilities dropped. Working set 16 to 23 MiB settled (48 MiB right after start); request 24Mi. Cutover egress is `toFQDNs` for `download.maxmind.com:443` only, with the L7 DNS rule it needs (worker showed it on and off). Not carried: `GeoLite2-City.mmdb` (the download fails with egress off and the app keeps running; effect on the audit log's location fields untested). SMTP looks unconfigured (no host key in the stored config, every email feature off; inferred from key names only). Untested: each hardening setting individually, whether the `/tmp` emptyDir is needed. Prod needs 1Password item `pocket-id` with fields `encryption-key` (the original's value) and `maxmind-license-key` |
| seerr | in progress (W12) | not started | |
| tautulli | in progress (W13) | not started | |

## Next action

- Parent: continue the services in W2's order on dev (seerr and tautulli are with W12 and W13, then jellyfin; beszel waits for the keep-or-drop decision), each following the miniflux pattern below. Miniflux, wallabag, couchdb, audiobookshelf and pocket-id are proven on dev.
- App pattern (set by W6, in `kubernetes/README.md`): `kubernetes/apps/<app>/ks.yaml` is the app's own Flux `Kustomization`; `app/` holds the namespace (Pod Security `restricted` where the image allows it), ExternalSecret, workloads, HTTPRoute and a default-deny CiliumNetworkPolicy set. Internet egress is a separate `egress-internet.yaml` left commented out until cutover. `scripts/migrate/<app>.sh` provides `dump` (read-only on the source), `restore` and `verify`.
- Static volumes (parent, 2026-12-03): bulk data on TrueNAS is a static `PersistentVolume` per cluster in `kubernetes/infrastructure/configs/<cluster>/volumes.yaml`, same name and `claimRef` on both; prod is NFS (`nfsvers=4.2,hard`), dev is a `hostPath` directory on the dev node because the dev cluster cannot reach TrueNAS. First one is `audiobooks`; on dev it is Available. The prod NFS mount from Talos is unproven, and the TrueNAS export still allows only docker-host.
- Dev secret overrides (parent, 2026-12-03): `infra-configs` on dev reads the optional Secret `flux-system/dev-secret-overrides` through `postBuild.substituteFrom`. Proven both ways on dev: without the Secret the fake store holds the placeholder; with it, the store holds a 64-character value whose SHA-256 prefix equals the source key file's. The Secret now exists on the dev cluster with Pocket-ID's real `ENCRYPTION_KEY` (read from docker-host over SSH, never printed, never in Git or the OCI artifact). It is readable by anyone with the dev kubeconfig on this laptop; `scripts/dev-cluster.sh down` removes it.
- CouchDB notes for cutover. CORS is done by CouchDB's own `[cors]` settings because the Gateway API CORS filter on this cluster rejects non-`http(s)` origins (`app://obsidian.md`, `capacitor://localhost`). Raw headers differ from Traefik's (204 instead of 200 on preflight, no `Vary`, an added expose-headers list, 401 for a disallowed origin's preflight); `verify` compares what a browser acts on. Only the LiveSync plugin's own check can confirm a real client accepts it. Gateway timeouts read from the generated `CiliumEnvoyConfig` and `cilium-config` on dev: stream idle timeout 300 s, route `maxStreamDuration` 0 s (no request timeout), upstream idle timeout 60 s; a silent long-poll is ended by CouchDB itself at 60 s, so no HTTPRoute timeout is set. The Cilium docs for these defaults were not fetched (unverified). The server uuid is committed in the ConfigMap; the original returns it unauthenticated at `GET /`.
- Unverified in the app pattern: that `fromEntities: ingress` is the documented identity for Gateway traffic in Cilium 1.20 (it works on dev: it is the only ingress rule on the app pod and the Gateway request succeeds); `verify`'s host-curl mode, which prod will use.
- Dev cluster state lives in a session scratch directory; `DEV_CLUSTER_STATE=<dir> scripts/dev-cluster.sh up` rebuilds it anywhere.
- 1Password locks after idle, which blocks pushes and `op` until the user unlocks it. It locked again late on 2026-12-03: the remote head is `ded9a236`, and the pocket-id commit `1d6e5dcd`, the audiobookshelf commit `9e0c5345` and everything after them are local only until the next unlock.
- Seerr and Tautulli (parent probe, 2026-12-04, read-only): both keep every secret inside their volume (`settings.json`, `config.ini`), so neither needs an ExternalSecret or a 1Password item. Both use SQLite in WAL mode (`-wal` and `-shm` present). Both point at Plex by the bare Compose name (`plex`, and Seerr also `radarr` and `sonarr`), which does not resolve from another namespace: cutover needs either a Service of that name in the app's namespace or an edit of the stored host names. Not built.
- 1Password facts (labels and limits only): the service-account token in vault `kubernetes` is valid and sees only that vault. Limits are 1,000 reads per hour per token and 1,000 requests per day for the whole account, so ExternalSecret refresh intervals must be long (hours, not minutes). The `cloudflare` item's token is in the field `credential`. Old `talos-secrets` and `talosconfig` documents from February 2026 exist; the new cluster gets a new secrets bundle under a new item name.
- **User decision needed before step 2 can be more than a 3 GiB node:** how to find memory. Options: stop the UniFi VM as the README describes (about 2 GiB), fit the second 32 GB DIMM, or accept a small node with services proven one at a time.

Open design items, not yet assigned:

- Renovate follow-ups from W7: the `kubernetes` manager currently extracts only `kubernetes-api` entries from `apiVersion` fields, so check what it does with real image lines once apps land; the Talos version strings in `talos/README.md` are prose and will not be bumped; the Nextcloud Postgres cap is keyed on the Compose file path and needs widening when Nextcloud moves.
- CI for `talos/` needs talosctl 1.14 or later, so it waits for a `flake.lock` bump.
- Tailnet access. Remote clients reach services today through `tailscaled` on docker-host. The cluster needs its own path (Tailscale operator or a subnet route).
- Source allow-lists. Traefik's `kds-media-only` middleware has no Gateway API equivalent per route. Likely shape: two Gateways with separate addresses, filtered by the router and a CiliumNetworkPolicy.
- The `truenas.local.elmurphy.com` route to a host outside the cluster with a self-signed certificate.
- Server-side calls to public hostnames (Collabora to Nextcloud, OIDC to Pocket-ID) need in-cluster DNS to resolve those names to the Gateway. Measured on dev 2026-12-03: a pod with no policy reaches the `internal` Gateway address from inside the cluster (HTTP 200 with `--resolve`), so hairpin through the Gateway works. But cluster DNS forwards to the node's resolver and returns docker-host's address for `pocket-id.local.elmurphy.com` and `miniflux.local.elmurphy.com`. So during the parallel run any pod allowed to reach that address by hostname would talk to the original, not the copy. Today the default-deny policies block it. The fix (a CoreDNS rewrite or template for `*.local.elmurphy.com` to the Gateway) is needed before any OIDC-dependent app is tested end to end and is not yet built.
- Pocket-ID key check (parent, 2026-12-03): the running container's `ENCRYPTION_KEY` (hash computed on the source) equals the host key file and the value in the dev store (SHA-256 prefix equal, 64 characters).
- Backups of local volumes (VolSync or plain restic), needed before cutover, not before.
- NFS exports allow only docker-host's address. Adding the node's address is an additive TrueNAS change for the parent.
