# kubernetes

Flux-managed platform layer for the Talos cluster. Two clusters share one definition: `dev` (Talos in Docker, `scripts/dev-cluster.sh`) and `prod` (a Proxmox VM).

## Layout

- `bootstrap/{base,dev,prod}`: the `FluxInstance`, applied once by hand (dev: by the script). Only the sync source differs.
- `clusters/{base,dev,prod}`: the Flux `Kustomization` objects, ordered `infra-crds` -> `infra-controllers` -> `infra-configs` -> `apps`, each with `wait: true` and `prune: true`.
- `infrastructure/crds`: Gateway API CRDs v1.6.3 (standard channel, remote files pinned by tag).
- `infrastructure/controllers`: Cilium, cert-manager, External Secrets, local-path-provisioner. Identical on both clusters except `LOCAL_PATH_DIR`.
- `infrastructure/configs/{base,dev,prod}`: LB pool, L2 policy, Gateways, wildcard certificate (base), issuer and secret store (per cluster).
- `apps/<app>/{ks.yaml,app/}`: one directory per app. `ks.yaml` is the app's own Flux `Kustomization` (`wait: true`, `prune: true`), so one failing app does not block the others and `dependsOn` can order them (Flux docs: https://fluxcd.io/flux/components/kustomize/kustomizations/#dependencies). `app/` holds plain manifests, identical on dev and prod.

## Apps

Add the next app:

1. Copy `apps/miniflux/` to `apps/<app>/` and rename.
2. List `<app>/ks.yaml` in `apps/kustomization.yaml` and, commented out, in `clusters/prod/apps/kustomization.yaml` (prod enables apps one at a time, see "Dev versus prod"). Add `dependsOn` in `ks.yaml` if it needs another app.
3. Add its secrets as an `ExternalSecret` (store `secrets`, `refreshInterval: 12h`, keys `<item>/<field>`) and matching fake entries in `infrastructure/configs/dev/secret-store.yaml`.
4. Keep the namespace label `pod-security.kubernetes.io/enforce: restricted` if the pods allow it, and the default-deny `CiliumNetworkPolicy` set.
5. `scripts/dev-cluster/validate.sh` picks up `apps/*/app` automatically.

Two traps to check for every new image, both met on dev with Immich:

- A Service's name becomes environment variables in every pod of its namespace (`IMMICH_PORT=tcp://…` for a Service named `immich`). Set `enableServiceLinks: false` when the app reads a variable of that name.
- Mount a claim at exactly the path the image declares as `VOLUME` (`docker buildx imagetools inspect <image> --format '{{json .Image}}'`). Mounted at the parent, the runtime puts a per-container scratch volume over the declared path, and the data is lost with the container. A migrate script's `verify` should check that the state directory sits on its claim (`on_claim` in `scripts/migrate/lib.sh`).
- A LinuxServer image (the arrs, Tautulli, qBittorrent, SABnzbd) starts through an s6 init that needs root and capabilities. Start the app's own binary as the Compose `PUID`/`PGID` instead (the command its service script ends in, visible in the original's process list), with `TMPDIR=/tmp` on an `emptyDir`. The pod then runs under `restricted` with a read-only root and no capabilities. Plex's own image (`plexinc/pms-docker`) has the same shape and is run the same way in `apps/plex`; what its init scripts would write from `PLEX_CLAIM` and `ADVERTISE_IP` is already in the restored `Preferences.xml`.
- An image whose start script insists on something the pod does not give it is started by that script's own steps without the one that fails. `apps/pinchflat` runs `/app/bin/docker_start` without its permission check, which writes a file into `/downloads` and `/etc/yt-dlp` and exits when it cannot (a read-only mount until cutover, a read-only root after it).
- An app that updates a binary in its own image at run time (Pinchflat updates `yt-dlp` in `/usr/local/bin`) gets that directory as an `emptyDir` filled by an init container from the same image, so the root filesystem stays read-only. A new pod starts from the image's version and updates again.
- Check how an image stops, not only that its replacement becomes ready: delete the pod and time it. qbitwebui's Bun runtime ignores SIGTERM as PID 1 and was killed after the full grace period; `apps/downloads` starts the image's own entrypoint under a shell parent that forwards the signal.

Calls between apps in different namespaces keep the bare host names the Compose stack stored: `routes.yaml` in the caller's `app/` directory holds an `ExternalName` Service per stored name in the caller's namespace, the caller's egress policy and the callee's ingress policy (in the callee's namespace), each naming the two workloads and the stored port. Flux applies and prunes both sides from the caller's Kustomization; the callee's namespace must already exist. The file stays commented out until the caller's cutover, because copies that can reach each other change each other. Order at cutover: the default `verify` while isolated, then the routes, then `VERIFY_ROUTES=1 verify`, then internet egress. The arrs and download clients share a namespace and already have the saved Service names: `apps/downloads/app/routes.yaml` holds only the two policy directions. Leave it commented out through the strict arrs and downloads verifies; enable it before the downloads opt-in check. qbitwebui's qBittorrent and Prowlarr routes remain on.

Parallel-run guard: an app's internet egress is off. At cutover, uncomment `egress-internet.yaml` in the app's `kustomization.yaml`, after the isolated `restore` and `verify` have passed. A `restore` refuses while a cutover egress policy is applied in the app's namespace; `refuse_cutover_egress` in `scripts/migrate/lib.sh` also refuses when the policies cannot be listed. `verify` checks the isolation from the app's own pod: it first proves the probe against the pod's own port, then requires a public address and a public name to time out. The Collabora image has no shell, so `nextcloud.sh` probes from that pod with the image's `openssl ocsp`, which has a connect deadline of its own: there a refused connection would read as blocked, and a `kubectl` timeout never counts as blocked. These files name the hosts an app may reach (`toFQDNs`), with three exceptions that allow public addresses only (private, tailnet and link-local ranges excluded): `apps/arrs`, because the indexer hosts are personal and cannot be named in this public repository, and `apps/plex`, because plex.tv's hosts and the image hosts its metadata points at are not a fixed short list (both HTTPS only), and `apps/downloads`, because peers, trackers and Usenet servers are neither a list of names nor nameable here: qBittorrent may use any port, SABnzbd TCP 563 and 443, and qbitwebui gets nothing. Six more (`apps/audiobookshelf`, `apps/couchdb`, `apps/jellyfin`, `apps/miniflux`, `apps/tautulli`, `apps/wallabag`) use the same public-address rule without a port limit: their destinations are not a fixed list, and no real traffic can be observed before cutover. Never use the Cilium entity `world` for internet egress: it is every address outside the cluster, private ranges included (measured on dev: with `world` a pod reached a private address on the node's network, with the public-address rule it did not). The rule is IPv4 only. Test such a file on dev with the app's real pods stopped, from probe pods that carry the app's labels and no data. Anything else that must not run beside the original is held back the same way, as a file left commented out in `kustomization.yaml` (for example Nextcloud's `cron.yaml`, its background-job runner).

An app whose configuration already lives elsewhere in this repository builds it from there instead of keeping a second copy: `apps/recyclarr` generates its ConfigMap from `docker/recyclarr/`, which the Compose stack reads until cutover. Flux builds with load restrictions off inside the source root (`kustomize.Build` in `fluxcd/pkg` sets `LoadRestrictionsNone` on a filesystem confined to the artifact), so `scripts/dev-cluster/validate.sh` passes `--load-restrictor LoadRestrictionsNone` and `scripts/dev-cluster.sh sync` copies `docker/recyclarr` into the dev artifact. Proven on dev; on prod the Git source carries the whole repository (unverified there).

Migration scripts live in `scripts/migrate/<app>.sh` (`dump`, `restore`, `verify`, and a dev-only `sample` where a library is sampled, or `dev-keys` for Recyclarr; Immich also has `cache`, which seeds its models on either cluster) with shared helpers in `lib.sh`. `dump` reads a running original by default; at cutover, stop the original's containers without removing them and run `dump` and `verify` with `SOURCE_STOPPED=1`, which requires them to be exited (the brief lists per app which containers stop and which database keeps running). A `verify` must not change the copy it checks: where it sends requests that could (Plex refreshes an item on a detail request when the item's folders look newer than its last refresh), it guards the request and checks afterwards that the tables are still equal to the dump. A library `sample` therefore keeps the source's directory times. An app with no switch for its own scheduled work is held in the restored data instead, by `restore`, on the copy only and until cutover: `plex.sh` (`HOLD_SCANS`) sets the scan and maintenance settings off, and `pinchflat.sh` (`HOLD_JOBS`) clears the two columns its nightly workers act on and cancels the queued jobs, and `downloads.sh` (`HOLD_TORRENTS`) stores every torrent stopped in its resume file, and `seerr.sh` (`HOLD_AVAILABILITY`) defers the one scheduled job measured to rewrite the copy while its backends are unreachable. `verify` then compares the copy with the dump as held. State without a database is compared file by file, with the files the app rewrites by itself named in the script and everything else equal; where the app stamps fields inside a file (qBittorrent's resume files once torrents run), decode the file and allow only the fields measured to change. A copy that sits for days also sees the app's own clean-ups (Prowlarr deletes history older than 30 days): accept exactly that, not the whole table. Copies that can reach each other act on each other as the originals do (an arr copy archives a finished job in the SABnzbd copy's history, paused or not): keep `verify` strict, stop the calling app first, dump the called app with or after it, and hold the route until both restores have passed the isolated verifies. An export whose order the app does not fix (Miniflux's OPML) is parsed and compared without that order, never byte by byte.

## Dev versus prod

Each cluster directory patches the shared `clusters/base` with a few `postBuild.substitute` variables and the source kind. Substitution keeps the manifests as plain single copies, and the Flux docs support it directly.

| Item | dev | prod |
| --- | --- | --- |
| Source | `OCIRepository` in a local registry, from the working tree | `GitRepository`, `feat/kubernetes-migration`, no credential |
| LB pool / Gateways | `10.5.0.200-210`, internal `.200`, media `.201` | `10.77.20.30-39`, internal `.30`, media `.31` |
| L2 interface | `^eth0$` | `^(eth\|en[ospx])[0-9a-z]*$` (usual virtio names, unconfirmed) |
| Issuer `local-issuer` | self-signed CA | Let's Encrypt, Cloudflare DNS-01 |
| ClusterSecretStore `secrets` | `fake` provider | 1Password SDK, vault `kubernetes` |
| `LOCAL_PATH_DIR` | `/var/lib/local-path-provisioner` | `/var/mnt/local-path-provisioner` |
| `GATEWAY_CERT_PUBLIC` (can a pod verify the Gateway certificate with public CAs) | `false` | `true` |
| `NODE_TLS_REJECT_UNAUTHORIZED` (for Node apps that call the Gateway by a public name) | `0` | `1` |
| Static volumes (`infrastructure/configs/<cluster>/volumes.yaml`) | `hostPath` under `/var/lib/dev-volumes/` on the dev node, holding a small sample | NFS on TrueNAS, same mount options as docker-host |
| Secret overrides | optional Secret `flux-system/dev-secret-overrides` | none |
| Apps | everything in `apps/kustomization.yaml` | the list in `clusters/prod/apps/kustomization.yaml`, empty until an app is enabled |

Prod does not start every app. Its `apps` Kustomization reads `clusters/prod/apps/kustomization.yaml`, a list that starts as `resources: []` with one commented-out line per app. To enable the first app, change that line to `resources:` and uncomment the app's line; later apps need only their line. This gates the apps, not the platform: the static volumes, the secret store and the issuer reconcile regardless. Do not comment an enabled app's line out again to stop it: with `prune: true` Flux deletes the child Kustomization, and that one's own pruning can delete the app's namespace and claims (for `arrs`, also the download clients' and Recyclarr's state). Keep the line and scale the workloads down in a prod-only change. Rendered offline only (`scripts/dev-cluster/validate.sh` builds the list for prod); not run on a cluster.

An app that needs a per-cluster value does not get its own copy per cluster. `infra-configs` renders the ConfigMap `flux-system/cluster-vars` (`GATEWAY_INTERNAL_IP`, `GATEWAY_CERT_PUBLIC`, `NODE_TLS_REJECT_UNAUTHORIZED`, and `quote` for use in app manifests) from the variables above (the `quote` variable there keeps `true` and `false` strings, as the Flux docs describe for numbers and booleans), and the app's `ks.yaml` lists it under `postBuild.substituteFrom` ([Flux post-build substitution](https://fluxcd.io/flux/components/kustomize/kustomizations/#post-build-variable-substitution)). Substitution then applies to every `${…}` in that app's manifests, so write a literal one as `$${…}`. Nextcloud's Collabora uses both: a `hostAliases` entry sends Nextcloud's public name to the Gateway, and certificate verification follows `GATEWAY_CERT_PUBLIC`.

A pod that must call another app by its public name (Collabora fetching settings from Nextcloud, Immich calling its OAuth issuer) needs three things, all measured on dev:

- a `hostAliases` entry sending the name to `${GATEWAY_INTERNAL_IP}`, because cluster DNS still returns the original before cutover;
- an egress rule to the Cilium entity `ingress` on port 443;
- an egress rule to the backend pods of that route on their own port. The Gateway's Envoy checks the calling pod's egress policy against the route's backend; without the rule the Gateway answers 403 "Access denied".

The backend's ingress policy needs no change (it admits only the Gateway), so the caller still cannot reach the backend's pod or Service directly, and every route whose backend its egress policy does not name stays 403.

## Static volumes

Bulk data that stays on TrueNAS is a static `PersistentVolume` per cluster, with the same name, access mode and `claimRef` on both. The app carries one `PersistentVolumeClaim` with `storageClassName: ""` and `volumeName: <name>`, so app manifests do not differ between clusters. The dev cluster cannot reach TrueNAS, so its volume is a directory on the dev node. A `PersistentVolume` binds to one claim, so when several apps use the same export each gets its own volume, named `<app>-<share>` (for example `jellyfin-media`); an app that needs only part of an export gets a volume whose path is that subdirectory. Do not use a `subPath` on these volumes: on the dev cluster a `subPath` of a `hostPath` volume mounts an empty directory.

Read-only volumes on prod come in two kinds. A volume that stays read-only for good (`jellyfin-music`, `plex-*`) is held by its pod: `readOnly: true` on the pod's claim volume and on the container mount. It also sets `readOnly: true` on its NFS source, but for a `PersistentVolume` the kubelet does not read that field (`getVolumeSource` in `pkg/volume/nfs/nfs.go` at v1.37.1 takes the claim volume's flag), and the `ReadOnlyMany` access mode only selects a claim: on dev a `ReadOnlyMany` volume mounted writable with both pod flags off. A volume that is read-only only until cutover (`nextcloud-data`, `immich-photos`, `arrs-media`, `arrs-music`, `pinchflat-downloads`, `jellyfin-media`, `downloads-torrents`, `downloads-usenet`) keeps the pod flags and carries the `ro` mount option as well, because the volume source of a `PersistentVolume` cannot be changed after creation (`spec.persistentvolumesource is immutable after creation`, measured on dev with Kubernetes v1.37.1; `ValidatePersistentVolumeUpdate` in `pkg/apis/core/validation/validation.go`), while `mountOptions` can be changed in place by Flux's server-side apply (also measured on dev) and apply at the next mount. Measured on dev against a throwaway kernel NFS server (NFSv4.2): `ro` refuses writes; after it is removed in place a new pod mounts read-write while an old pod keeps its read-only mount; read-only and read-write mounts of the same export keep their own modes on one node in either mount order; a subdirectory of an export mounts; a hardlink works inside one mount and fails across two mounts of the same export. Unproven until prod: all of it on the prod node's kernel against TrueNAS.

## Dev secret overrides

The dev `ClusterSecretStore` holds fake values. A few restored databases are readable only with the original's key (Pocket-ID's `ENCRYPTION_KEY`). For those, the fake value is written as `${VAR:=placeholder}` and `infra-configs` on dev reads the optional Secret `flux-system/dev-secret-overrides` through `postBuild.substituteFrom` (Flux docs: https://fluxcd.io/flux/components/kustomize/kustomizations/#post-build-variable-substitution). The Secret is created by hand from the source and is never in Git; without it the placeholder applies. Substitution runs after the build, so YAML quotes around `${VAR}` do not survive it: a value made only of digits becomes a number and the apply fails (met on dev with an all-digit test key). Write new entries as `${quote}${VAR:=placeholder}${quote}`, as `radarr/api-key` and `sonarr/api-key` are; `scripts/migrate/recyclarr.sh dev-keys` fills those two from the restored copies. The older `pocket-id/encryption-key` entry is not wrapped and works with its current value.

## Prod bootstrap secret

Created by hand, never in Git:

- Namespace `external-secrets`, Secret `onepassword-service-account`, key `token` (the 1Password service account token).
- Cloudflare token: ExternalSecret key `cloudflare/credential` in `infrastructure/configs/prod/issuer.yaml` (item `cloudflare`, field `credential`).

1Password limits are 1,000 reads per hour per token and 1,000 requests per day per account, so every ExternalSecret needs `refreshInterval: 12h` or longer.

## Gateways

`internal` serves everything; `media` is for Plex and Jellyfin only, and the router will allow the kids' VLAN to reach only the `media` address. HTTPS listeners accept routes from all namespaces; HTTP listeners accept only the `gateway` namespace, where the redirect route lives.

## Pod Security

Talos default (enforce `baseline`) everywhere. `local-path-storage` is labelled `privileged` because its helper pods use hostPath. All other namespaces use the default.

## Offline validation

`scripts/dev-cluster/validate.sh [dev] [prod]` builds every path (with `--load-restrictor LoadRestrictionsNone`, as Flux does) and runs `kubeconform -strict`. Gateway API CRD files are skipped because the schema catalog has no entry for them.
