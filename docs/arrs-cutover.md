# Media automation and Seerr cutover

Bring these nine workloads over in one maintenance window. The staging change
installs the releases with zero replicas and leaves Docker peer NAT and DNS
alone. `replicas: 1` starts each app; `replicas: 0` stops it under Flux. Do not
use HelmRelease suspension or manual Deployment scaling as a stop. `arrs` and
`seerr`, their state claims, and both NFS PV/PVC pairs are prune-protected.
A Ready parent Kustomization is not an app-readiness check.

## Rehearse before scheduling the window

Keep RouterOS and public DNS unchanged. Use disposable claims (and temporary
secret values where necessary) and never attach the live 749-torrent state to
a second qBittorrent. Use disposable qBittorrent config and a tiny local test
torrent to check start, shutdown, and resume. Do not use the production torrent
payload for that test. For the other apps, use a separately restored copy;
set `readOnly: true` on every media and music mount. Pause download/import/
notification/sync jobs where supported. Do not assume those settings alone
are an isolation boundary: before starting any pod, install a temporary Cilium
policy with `egressDeny: [{toEntities: [all]}]` in each namespace, selecting
only the rehearsal pods. Check the installed policy and verify denial from a
probe in the same policy identity using disposable data before using real
restored data. No DNS or private-server calls are needed for this offline test.
Omit both the peer Service/pool and HTTPRoutes from the rehearsal Git revision;
use local authenticated port-forward or `exec` to inspect the isolated copy.
Check read-only mounts and no public connectivity. Stop to zero and confirm
termination before reverting the isolated configuration. Do not reuse modified
rehearsal state for the real restore.

Budget qbitwebui's full 60 s grace period: it has no SIGTERM handler and
was killed after that period, with its DB intact. Check the DB after stopping
it. Real media mounts, hardlink imports, the real torrents, internet access
and Seerr's Plex connection remain untested.
For dependency tests use a separate default-deny phase allowing only the
necessary disposable Services, never live backends or public internet. An
allow rule cannot override the deny-all used for offline startup.

Confirm `/run` is executable and owned as expected under restricted Pod Security. Test qBittorrent's
and SABnzbd's Pod-IP probes without disabling host validation. Check node memory
under representative scan/import, torrent and SAB repair/unpack activity:
require 15% available on the node, 2 GiB available on Proxmox, and no OOM kills.
Nightly VolSync backups cover all nine local state volumes. Retained local PVCs
aren't an off-site backup, so restore each volume from Backblaze before retiring
the original copies. NFS payload is protected separately. Keep the pre-start
backups for rollback.

## Stop, copy and validate

1. Confirm the dependency graph/settings and sizes still match the baseline.
   Check claims bind and both integration ExternalSecrets and all nine backup
   ExternalSecrets are Ready. If the Seerr recipient handoff cannot be
   arranged, defer the **whole first wave**.
   Test the Docker media hostnames over HTTPS from the intended pod identities
   before permitting normal jobs. Snapshot local state and the relevant NFS
   datasets for recovery, with source apps quiesced for the final copy. Save
   router config and agree how to reverse both DNS planes. Check the 5m LAN
   DNS TTL and the public TTL separately.
2. Freeze new Seerr requests and download/import jobs. Disable automatic
   Portainer recreation for **these services**, including those in the shared
   Arrs, downloads, and Plex stacks; keep Plex and Tautulli on Docker. Stop
   Seerr and Recyclarr, then the three Arrs and Prowlarr, then qbitwebui and the
   two downloaders. Gracefully stop qBittorrent after recording the current UI
   count; allow libtorrent to flush resumes. Confirm every Docker process is
   gone, and that all nine Helm releases still specify and have zero replicas.
3. Copy each app's entire stopped **local** named volume `<app>-data` (verify
   the inspect mount first). Preserve dotfiles, SQLite WAL and base files
   together, logs, settings, and qbitwebui's salt. Exclude volatile `*-shm` and
   sockets. Do not copy media into the local state claim or perform any chown
   on NFS. Mount only `<app>-data` in a restricted helper. The app destination
   path is `/config`, except `/app/config` for Seerr and `/data` for qbitwebui.
4. Compare before any edits or startup: required SQLite databases must pass
   integrity checks with equal table counts and state content hashes. Require
   a one-to-one nonempty `.torrent`/`.fastresume` file set matching the fresh
   source UI count (749 at review time). Copy equality is **not** proof of
   libtorrent accepting resumes. Using the source WebUI/API while it is still
   running but jobs are paused, capture the torrent save roots and file lists
   privately, with no credentials or paths in command logs. After the stop,
   compare existence, size, and mtime for those payload paths on both mounts;
   include temporary/incomplete paths and test readability under UID 1215 on
   the actual NFS mount. Use a separate read-only media inspection pod, not
   the restore helper; do not proceed on any unexpected missing or changed file.
   When building these paths from a `.torrent` file, first remove U+200E,
   U+200F and U+202A to U+202E from each name, as libtorrent does. Otherwise
   14 complete torrents look as if their files are missing.
   **Known gap:** one of the 749 torrents has no file on the NAS because it has
   never downloaded anything. The other 748 have all their files. Recount before
   the stop, and treat a missing file as a fault unless its resume data records
   no downloaded pieces.
   Verify qBittorrent does not pin a Docker interface/address and listens on
   25565. Keep a recoverable untouched copy of all stopped state. On first
   start keep torrents stopped where possible; if any unexpected recheck
   starts, stop, preserve evidence, and investigate instead of forcing a
   recheck or reusing partially rewritten resume data.

### Restricted restore example

Set `$APP` to one of the nine known app names. Use namespace `arrs` and UID/GID
1215 except Seerr (`seerr`, 1000) and Recyclarr (`arrs`, 1000). Substitute
`APP`, `NAMESPACE`, and `UID` below. Use a fresh empty claim; a failed copy
must not be overlaid on a previous attempt. No privileged init or foreign
ownership. The SABnzbd image below is already pinned for this wave; its
Python and BusyBox `tar` run directly, bypassing s6.

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: restore-APP
  namespace: NAMESPACE
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: UID
    runAsGroup: UID
    fsGroup: UID
    fsGroupChangePolicy: OnRootMismatch
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: restore
      image: ghcr.io/linuxserver/sabnzbd:5.1.3-ls285@sha256:b41d0e9402e150fe9f913cb5a69888655df6722444a4dd9fbfe44f60c24db077
      command: [/bin/sh, -ec, 'test -w /restore; exec sleep 86400']
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: [ALL]}
      resources:
        requests: {cpu: 10m, memory: 64Mi}
        limits: {memory: 128Mi}
      volumeMounts:
        - {name: state, mountPath: /restore}
  volumes:
    - name: state
      persistentVolumeClaim: {claimName: APP-data}
```

Use Bash with `pipefail`; do not enable command tracing. `$baseline` is a
private path outside the repository for the sanitized JSON. Use the parity
script with no extra arguments except for qBittorrent, where `extra` should be
`(--torrents 749)` or the freshly measured count. Keep the transfer on SSH and
Kubernetes exec; do not save the archive in this repository. Treat all error
logs as private. BusyBox `tar -o` means do not restore owner/group on extraction.
Verify complete tree ownership, read/write permissions including DB WAL parent
directories, and no stale IPC before deleting the helper.

```bash
set -euo pipefail
src="/var/lib/docker/volumes/$APP-data/_data"
check=scripts/arr-state-parity.py
ssh -T "$DOCKER_SSH" sudo -n python3 - "$APP" "$src" "${extra[@]}" \
  < "$check" > "$baseline"
ssh -n "$DOCKER_SSH" "sudo -n tar --exclude='*-shm' -C '$src' -cf - ." |
  kubectl -n "$NAMESPACE" exec -i "restore-$APP" -- \
    sh -ec 'umask 077; tar -xof - --no-same-permissions -C /restore'
kubectl -n "$NAMESPACE" exec -i "restore-$APP" -- \
  python3 - "$APP" /restore "${extra[@]}" --expect-json "$(<"$baseline")" < "$check"
```

## Start, verify and switch

5. Edit only the destination settings, retaining all integration credentials.
   Do not change Seerr's selected media-server type. Use these old-to-new forms:

   | Setting | Destination setting |
   |---|---|
   | Radarr/Sonarr enabled Plex and Jellyfin connections | `http://plex:32400` / `http://jellyfin:8096` to HTTPS, TLS on, port 443 at `plex.local.elmurphy.com` / `jellyfin.local.elmurphy.com` |
   | Seerr configured Plex server | `http://plex:32400` to `https://plex.local.elmurphy.com:443`, retain machine association and libraries |
   | Seerr Jellyfin | Not currently configured. If selected in the future, use `https://jellyfin.local.elmurphy.com:443`; no direct 8096 exception |
   | Seerr Radarr/Sonarr | Keep `http://radarr:7878` / `http://sonarr:8989` by using `http://radarr.arrs:7878` / `http://sonarr.arrs:8989` across namespaces |
   | Arr clients/indexers, Prowlarr applications, Recyclarr APIs | Keep short Service names in `arrs` and their existing ports; keep Prowlarr's advertised URL `http://prowlarr:9696` |
   | qbitwebui Prowlarr integration | `https://prowlarr.local.elmurphy.com` to `http://prowlarr:9696`; keep `http://qbittorrent:8080` and the encryption material |
   | SABnzbd host whitelist | Keep `sabnzbd.local.elmurphy.com` and `sabnzbd`; remove only the obsolete Docker container hostname |

   Both media hostnames resolve to Docker's LAN address from cluster DNS. The
   live Plex and Jellyfin routers have no IP allowlist and a connection from
   the node returned 200 for both; do not widen Seerr's or a shared allowlist.
   The three allowed callers have TCP 443 reachability to the Docker host,
   not to a port dedicated to Plex or Jellyfin; Traefik/app auth remains in
   force. Retire these exceptions with the respective Docker servers.
6. Reconcile replicas one app at a time: qBittorrent, SABnzbd, Prowlarr, the
   three Arrs, then qbitwebui and Seerr, with Recyclarr last. Confirm Ready
   releases and endpoint slices. Test download-client and indexer auth,
   Prowlarr search/sync, qbitwebui decryption and torrent access, SAB queue
   and TLS news, Arr media callbacks, and a controlled Seerr request/scan.
   Test a controlled eligible Radarr and Sonarr import: source and target must
   have equal device and inode and link count at least 2. Do not assume a
   hardlink between Lidarr's separate mounts. Compare the full Recyclarr config
   including custom formats with the final Docker copy before first start;
   start away from the 04:00 schedule and run `recyclarr sync --preview` against
   both Arrs before allowing a scheduled sync. The Kubernetes config is then
   authoritative; reconcile and restart deliberately for ConfigMap/env changes.
7. Require readiness and owner approval before [switching RouterOS and DNS](#first-wave-router-and-dns).
   Use the [Seerr-only sharing steps](media-cutover.md#seerr-only-device-and-the-first-wave)
   for enrollment and recipient testing. If handoff fails after activation,
   fix it inside the window or [roll back the dependent apps together](#roll-back).
   Never restart Docker Seerr alone while Docker Radarr and Sonarr are stopped.
8. After acceptance, resume the paused jobs and notifications, and reopen
   Seerr requests.

### First-wave Router and DNS

Prepare one activation change; leave staging unchanged until the apps and
peer Service are ready. Preserve the existing gateway permits and denies.

- In `ansible/group_vars/routeros.yaml`, set `routeros_qbittorrent_peer_vip`
  to `10.77.80.40` and make `routeros_qbittorrent_peer_target` select it when
  `routeros_enable_cluster_gateways` is true, otherwise
  `routeros_docker_host_srv_ip`. Add `lidarr`, `prowlarr`, `qbittorrent`,
  `qbitwebui`, `radarr`, `sabnzbd`, `seerr` and `sonarr` to
  `routeros_gateway_apps` as `home_lan`. Keep all Docker names in
  `routeros_docker_app_names` as fallback inventory, including the moved
  ones; Recyclarr has no web name to move.
- In `ansible/roles/routeros/tasks/firewall-policy.yaml`, add the peer VIP
  `/32` via `network.infrastructure.talos` to `_routeros_gateway_routes_yaml`
  when gateways are enabled. Use the existing WAN-only TCP/UDP 25565
  `_routeros_qbittorrent_dstnat_policy_yaml` and the two matching
  `connection-nat-state: dstnat` accepts in `_routeros_forward_policy_yaml`,
  now targeting the VIP. Add a forward drop to the VIP immediately after
  those accepts, ahead of broader allows, only when gateways are enabled.
- In `ansible/roles/routeros/tasks/verify.yaml`, the observed `_routes` filter
  currently takes only `network.gateways` addresses. Include
  `routeros_qbittorrent_peer_vip` in its `/32` candidate list whenever the
  variable is defined, **including with gateways off**, so a stale VIP route
  fails verification. Keep the exact desired-route comparison, Talos
  next-hop and active-route checks. The new route comment must still match
  `^Cluster gateway .*managed: routeros role.*` in the role's `main.yaml`
  so it reconciles and is removed when disabled. The role applies routes
  and DNS before verification; a failed verify does not undo them.
- Update `ansible/tests/routeros-firewall-policy.yaml`: enabled expects the
  sixth route, the two VIP DNAT/accept rules before the VIP drop, and one
  5m record at `10.77.80.10` for each moved name; all other Docker answers
  and Grafana stay as before. Disabled expects Docker NAT and DNS with no
  VIP route/drop. Retain uniqueness and the allow/deny checks. The CI step
  `Compare Docker app names with the router's DNS records` still compares
  the exact Docker inventory, so it needs no change under this fallback
  model. Don't remove the moved names to make runtime records disjoint.
- In the public DNS provider (not configured in this repo), set specific A
  records for the eight web names under `local.elmurphy.com` to the `home`
  tailnet address `10.77.80.11`; keep the wildcard for unmoved Docker apps.
  qBittorrent's public WAN peer endpoint and port don't change; the web A
  record is not the peer endpoint. Friends use Seerr's shared-device URL,
  not the public gateway record. Stopping Docker Seerr breaks the old share's
  Seerr URL, but not Docker Plex playback.

After an approved router reconciliation, verify exact LAN/public answers
and the allow/deny matrix from main Wi-Fi, guest, KDS, management and tailnet.
Test real WAN TCP and UDP peers and verify source IP, reply NAT, trackers and
outbound peer ports; WAN must not reach 8080 or other ports on the VIP. If WAN
traffic hits RouterOS but never reaches Cilium, check Talos ingress counters
before considering a separately approved firewall change. Don't add a Talos
rule or reboot by default.

## Roll back

Roll the dependent apps back together; do not start Docker Seerr without
its Docker Radarr and Sonarr. Freeze requests and job creation. Capture a
stopped Kubernetes state backup
separately, commit all affected replicas to zero and wait for actual pod
termination before restarting Docker. Revert only this wave's gateway
mappings and public A overrides, and return `routeros_qbittorrent_peer_target`
to `routeros_docker_host_srv_ip` with no peer VIP route/drop. Keep unrelated
working gateways. Verify both transport forwards and DNS; peer conntrack may
need to expire before the destination changes. Re-enable the Docker services
against their original untouched volumes, check health, and only then allow
Portainer automation and new work. Never mix database files from the two sides.
Going back this way loses every Kubernetes-side DB/config change since the copy:
new Seerr requests, queue/history/seed progress, added or changed Arr records,
profiles, qbitwebui changes, and similar state. Writes to the shared NFS are not
undone by rolling back app state; imported, renamed or deleted media may need
manual reconciliation or a separately approved selective snapshot restore.
