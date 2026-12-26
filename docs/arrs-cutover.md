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

Prove each pinned image starts under restricted Pod Security, `/run` is
executable and owned as expected, and graceful stop works. Test qBittorrent's
and SABnzbd's Pod-IP probes without disabling host validation. Check node memory
under representative scan/import, torrent and SAB repair/unpack activity:
require 15% available on the node, 2 GiB available on Proxmox, and no OOM kills.
Backups are follow-up under the current migration brief, not an excuse to call
retained local PVCs an off-site backup. Arrange VolSync plus an off-site restore
of all nine local state volumes before retiring the original copies; NFS
payload is protected separately. Keep the pre-start backups for rollback.

## Stop, copy and validate

1. Confirm the dependency graph/settings and sizes still match the baseline.
   Prove claims bind, the two ExternalSecrets are Ready, and the owner accepts
   the access change or has a functioning replacement for Seerr friends.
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
7. Only on readiness and owner approval, apply the cutover router patch's
   firewall and DNS together: WAN TCP+UDP 25565 destination NAT to
   `10.77.80.40`, WAN dstnat-only forwards then a drop for the peer VIP, its
   Talos next-hop `/32`, and eight `home_lan` app names. Confirm exact DNS
   answers and allow/deny matrix from the main Wi-Fi, guest, KDS, management,
   and intended tailnet clients. Gateways-off configuration sends peer NAT
   and Docker names back to Docker; it does not itself restart Docker apps.
   With no optional Talos rules, exercise a real WAN TCP peer and UDP peer.
   Check RouterOS NAT/forward counters, Cilium flow to the qBittorrent endpoint,
   source IP, reply/return NAT, outbound arbitrary peer ports and trackers.
   Verify WAN cannot reach 8080 or another port on the VIP. Only consider the
   optional Talos patch if WAN packets hit the route, never reach Cilium's
   backend and Talos ingress drop counters isolate the host firewall as the
   cause. Repeat TCP/UDP and UI-isolation checks after any allowed change and
   after the next separately approved reboot.
8. Coordinate public DNS and friend access separately. Public DNS currently
   goes to Docker's shared Tailscale machine. Stopping Docker Seerr removes
   that Traefik backend; friends using that URL lose Seerr access, not Plex
   playback. The owner's subnet routes are not carried by a machine share.
   Keep Docker Plex where it is and use the already drafted Seerr entry of
   the dedicated friends share, pointing directly to the `seerr` Service
   with a tightly scoped ingress allowance, if the owner approves that
   pending share. It is not part of this patch and not proven. Otherwise
   coordinate an outage with friends or defer this wave. Do not widen the
   home gateway or invent a second proxy. Verify a real outside friend account
   can open Seerr and still cannot reach unrelated apps before calling it done.

## Roll back

Freeze requests and job creation. Capture a stopped Kubernetes state backup
separately, commit all affected replicas to zero and wait for actual pod
termination before restarting Docker. Revert the router patch and public DNS
changes, checking both transport forwards and DNS; existing peer conntrack may
need to expire before the destination changes. Re-enable the Docker services
against their original untouched volumes, check health, and only then allow
Portainer automation and new work. Never mix database files from the two sides.
Going back this way loses every Kubernetes-side DB/config change since the copy:
new Seerr requests, queue/history/seed progress, added or changed Arr records,
profiles, qbitwebui changes, and similar state. Writes to the shared NFS are not
undone by rolling back app state; imported, renamed or deleted media may need
manual reconciliation or a separately approved selective snapshot restore.
