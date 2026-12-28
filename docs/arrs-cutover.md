# Download apps: restore and rollback

Keep qBittorrent, qbitwebui, SABnzbd, Prowlarr, Radarr, Sonarr, Lidarr and
Recyclarr together on rollback. [Seerr moves separately](media-cutover.md#seerr-cutover).

## Restore and compare state

Use each app’s `backup.yaml` and the [VolSync restore example](media-cutover.md#prove-the-real-state-backups).
Restore each nightly backup to a separate empty claim before retiring any
Docker copy. A retained PVC is not an off-site backup. VolSync covers local
state, not the shared NFS payload. Keep the original stopped volumes and
backups intact. Do not mix database files from the two sides.

- Copy the whole stopped `<app>-data` volume. Confirm the mount first. Keep
  dotfiles, settings, SQLite databases and WAL files together, including
  qbitwebui’s `.salt`. Skip sockets and volatile `*-shm` files. Do not copy
  the NFS payload into the claim or change ownership on NFS. The apps mount
  state at `/config`, except qbitwebui at `/data`.
- Before editing settings or starting an app, compare against the matching
  cold source. Use [the parity script](../scripts/arr-state-parity.py) for
  file counts and hashes, symlink targets, SQLite integrity and table counts.
  Run it as `python3 scripts/arr-state-parity.py APP TREE` on the source.
  Save its JSON privately and pass it with `--expect-json` on the restore.
  For qBittorrent also pass `--torrents` with the count recorded on the
  source before stopping it. A mismatch blocks startup. Check ownership,
  access to DB parent directories and the absence of stale IPC separately.
- Allow qbitwebui its full 60 s to stop and check its DB afterwards. Let
  qBittorrent stop cleanly so libtorrent can flush its resumes.
- Never start a second qBittorrent with production state. For a rehearsal,
  use disposable claims, a small local torrent and no production payload.
  Keep all shared mounts read-only and verify the policy blocks egress
  before testing restored state. Omit routes and the peer Service and pool
  from the rehearsal, not from the live deployment. Remove the rehearsal
  before using the restored state in production.

### Restricted restore example

Substitute `APP`, `NAMESPACE` and `UID`. Use namespace `arrs` and UID/GID
1215, except Recyclarr (`arrs`, 1000) and Seerr (`seerr`, 1000). Mount only
one fresh local claim. Start over on a fresh claim if a copy fails. The
pinned SABnzbd image supplies Python and BusyBox `tar` without running s6.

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

Stream only stopped data. Use Bash with `pipefail`, no tracing or file-name
logs. With BusyBox, `tar -o` keeps the helper's ownership on extraction.
Check permissions as the app UID, then remove the helper before startup.

## Check torrents, mounts and integrations

- qBittorrent needs one nonempty `.torrent` and one `.fastresume` per torrent.
  File parity does not prove libtorrent accepts the resumes. Record the save
  roots and file lists privately while the source runs with jobs paused.
  Compare existence, size and mtime on both mounts, including incomplete
  paths. Check readability as UID 1215 on the actual NFS mount with a
  separate read-only inspector. Strip U+200E, U+200F and U+202A through
  U+202E from torrent file names when deriving these paths, as libtorrent
  does. A missing file is a fault unless the resume data records no
  downloaded pieces. Check qBittorrent listens on 25565 and does not pin a
  Docker interface or address. If a surprise recheck starts, stop and investigate.
- Radarr and Sonarr use the same `/data` media mount for downloads and
  imports. Test an eligible import in each: equal device and inode with
  link count at least 2. Do not assume hardlinks across Lidarr’s separate
  `/data` and music mounts.
- Keep Radarr/Sonarr’s Plex and Jellyfin connections on HTTPS port 443 with
  TLS enabled while those servers are on Docker. Keep qbitwebui’s Prowlarr
  URL at `http://prowlarr:9696` and its qBittorrent URL at
  `http://qbittorrent:8080`. Keep short Service names within `arrs`.
  SABnzbd’s whitelist includes `sabnzbd.local.elmurphy.com` and `sabnzbd`.
  Test Pod-IP probes without disabling host validation. Check download
  and indexer auth, Prowlarr sync, qbitwebui decryption, SAB queue and TLS
  news, and the Arr callbacks. Check Recyclarr's custom formats and run
  `recyclarr sync --preview` before allowing the 04:00 sync.

## Router and peer forwarding

Check the seven web names against `home_lan` (`10.77.80.10`) and
their public tailnet address (`10.77.80.11`). Recyclarr has no web name. The qBittorrent web record is
not its peer endpoint. With gateways enabled, RouterOS routes the peer VIP
`10.77.80.40/32` via Talos, forwards WAN TCP and UDP 25565 with DNAT, then
drops other forwards to the VIP. With gateways disabled, peer NAT targets
Docker and the VIP route and drop must be absent. Check the exact route and
rule order in [the router policy tests](../ansible/tests/routeros-firewall-policy.yaml).

Verify both transport forwards, peer source IP and reply NAT. WAN must not
reach port 8080 or other VIP ports. Check Talos ingress counters if RouterOS
receives traffic that never reaches Cilium. A failed router check does not
undo changes. Apply the corrected or reverted config and verify again.

## Roll back

Follow the [shared rollback order](kubernetes-migration.md#how-one-app-moves)
for all eight apps. Freeze downloads, imports, sync and Seerr requests. Keep
a separate cold cluster copy. Revert the download activation changes and
explicitly remove their cluster routes, peer Service and scheduled backup
sources in Git. Zero replicas alone does none of those. Retain the claims
and NFS objects. Verify Flux applied the rollback and no writers or backup
movers remain before starting any retained Docker download container.

Restore the three Docker stack definitions and inventory. Start the retained
containers against their original volumes. If using salvaged state instead,
verify it first and restore the matching Docker endpoints; do not put cluster
Service names into Docker settings. Test dependencies and start Recyclarr last.
Then restore only the affected router and public DNS entries and Docker peer
NAT. Remove the VIP route and drop without touching unrelated gateways. Check
LAN and public answers, both peer transports and reply NAT. Peer conntrack
may need to expire before the destination changes.

Keep Seerr requests closed unless Seerr can reach both Arrs on its own side.
Do not run Docker Seerr against cluster Arrs or leave cluster Seerr taking
requests after the Arrs revert. Rollback to old volumes loses queue, history,
seed progress and DB/config changes. Imports, renames and deletions on NFS
are not undone. Reconcile them or arrange selective snapshot recovery.
