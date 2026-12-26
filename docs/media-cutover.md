# Plex, Tautulli and friends’ access cutover

Plex, Tautulli and `friends-media` stage at zero replicas. No new routes or
backups are active. Keep Jellyfin on Docker with QSV, its existing DNS and
published 8096 until the owner approves the GPU move. Its measured peak was
1,325 MiB, above the old draft’s 1 GiB cap, and 312 of 500 recent playback
records were transcodes. Audit saved direct URLs before changing DNS; the
live socket sample did not establish which clients use them.

## Prepare storage and rehearse

1. Verify claims bind and check space. `plex/plex-data` is 12 GiB (source
   6.65 GiB); `tautulli/tautulli-data` is 2 GiB (source 422 MiB). Verify NFS
   readability at `/data/media` and `/data/music` as 1000:1000. Both are
   read-only; never copy or change ownership on NFS.
2. With app replicas at zero, mount each empty config claim once using a
   restore helper to format it. Only then open a second PR listing each
   `backup.yaml` in its app `kustomization.yaml`, appending `plex` and
   `tautulli` to `home-platform`’s existing namespace list, and adding the
   same ExternalSecret Ready expression as the other apps to both Flux
   steps. VolSync starts its first copy immediately, not at the cron time.
   Keep existing entries. Plex needs the privileged mover annotation and
   no mover `fsGroup`; its config has mode-0600 files owned by both root and
   1000. Tautulli’s mover uses 1000:1000.
3. Rehearse each pinned image with **fresh disposable config** in a separate
   namespace, DNS-only egress, no pod ingress, no routes and no production
   claim, token, accounts or advertisement. Use a local-only port-forward.
   Never boot a copy of production Plex as a rehearsal. Check `/identity`
   and run a forced CPU transcode of a local test fixture. If unclaimed
   offline playback is blocked, test the bundled transcoder and still require
   real forced playback in the cutover window. Run Tautulli’s exact command
   as 1000:1000 under restricted Pod Security, with its read-only image and
   writable `/config` and `/tmp`. Require `/status`, config writes across
   restart and clean SIGTERM. The [pinned Dockerfile][tautulli-dockerfile]
   creates `/lsiopy`; its [app init][tautulli-init] only fixes `/config`
   ownership. The direct command assumes the helper prepared that volume.
4. Measure representative concurrent transcodes, scanning, scratch, and
   backup overlap. Require no stalls or OOMs and the [C3 memory gate](kubernetes-migration.md#acceptance-criteria).
   Docker peaks did not measure CPU-only Plex. Delete the disposable pods
   before restoring production state.

## Seerr-only device and the first wave

**Settle identity before starting `friends-media`.** A tagged machine cannot
be shared with outside users. Sharing quarantine restricts calls into the
recipient’s tailnet, not access to the home tailnet granted to the device’s
user. An inbound grant to the device cannot cancel the owner’s outbound
source grants; blocking tailnet IPs in pod policy does not prove the
Tailscale daemon cannot use its granted reachability over relays.

- **Recommend:** enroll the untagged device as a separate, owner-controlled
  non-admin tailnet member. Check the plan’s member allowance and approval
  settings. Invite only that identity, not the friends. Check overlapping
  wildcard/member/group grants and require no source access to other tailnet
  devices, subnet/gateway destinations or admin services. An Owner, Admin or
  IT admin shares the machine. This avoids rewriting the owner’s grants.
- **Alternative:** use the owner’s identity only if the owner first narrows
  the applicable grants and proves the same outbound isolation without
  breaking their other devices. Otherwise defer enrollment. See Tailscale’s
  [sharing and quarantine][sharing], [user management][users], [roles][roles]
  and [grants][grants]. This draft does not change tailnet policy.

Before login, confirm the Alloy exclusion is running for both Tailscale
containers and that newly emitted pod logs do not reach Loki. Use restricted
direct pod logs for the login link; do not print it in a shared terminal,
report or Git. Prior Loki entries are not removed by this exclusion. Do not
restart `tailnet-router` or the node. After owner approval, set only
`friends-media` to one replica in Git and authenticate with the agreed
identity. No tags, auth key, subnet routes, exit-node advertisement or Funnel.
Protect the retained state PVC like credentials; if lost, revoke the old
device and authorize a replacement rather than reusing its grants blindly.

Enable MagicDNS and tailnet HTTPS if needed. Share only this machine with the
intended recipients and grant only TCP 8443 to the exact device. Send the
actual `https://<serve-fqdn>:8443/` privately; the name can appear in
certificate transparency. Keep Seerr sign-in. Verify `/readyz`, TLS, a real
recipient login/request, denials, and identity persistence across a deliberate
restart **of this device only**. Readiness does not test the backend.
The Seerr request is a handoff check once Seerr is running; coordinate a
recipient and roll back Seerr if it fails.

Move Arrs and Seerr first using [their runbook](arrs-cutover.md). Leave Plex,
Tautulli and Jellyfin on Docker during that wave. Cluster DNS points the
Docker HTTPS names at Traefik; Plex `/identity` and Jellyfin `/health`
returned 200 from a restricted pod, while Seerr and Tautulli returned 403.
Do not widen Traefik or add a proxy, NodePort or gateway exception.

| Placement | Plex callers |
| --- | --- |
| All on Docker | Radarr, Sonarr, Seerr and Tautulli use `http://plex:32400` on the Docker bridge. It is not a host port. |
| Plex on Docker, Arrs/Seerr in Kubernetes | Radarr, Sonarr and Seerr use `https://plex.local.elmurphy.com:443` via the existing Docker-LAN TCP 443 rule. Tautulli stays on Docker; its cluster policy has no Docker path. |
| Plex in Kubernetes, callers on Docker | No staged path from Docker to the Gateway or ClusterIP. Do not use this placement. Stop Docker Tautulli before stopping Plex. |
| All in Kubernetes | All four use `http://plex.plex.svc.cluster.local:32400`. Set Tautulli’s URL manually and verify discovery doesn’t overwrite it. |

Keep Radarr/Sonarr’s Docker TCP 443 for Jellyfin notifications and Seerr’s
exception **until the Plex rollback window closes**. Seerr calls `radarr.arrs:7878`
and `sonarr.arrs:8989`. Preserve integration keys and library associations.

## Plex and Tautulli cutover window

**Friends lose Plex when Docker Plex stops**, even if the old share remains.
Schedule that outage and prepare the replacement before stopping Plex. If
its recipient, grant or private advertisement isn’t ready, defer Plex and
keep Tautulli on Docker. The shared device remains Seerr-only until this window.

1. Pause imports/notifications and Seerr requests/sync. Record settings
   privately. Disable Docker restart policy and Portainer/automation
   recreation for both source containers. Confirm zero target pods and
   unlisted routes. Stop Docker Tautulli, then Plex, cleanly. Verify both
   stopped; keep Docker Plex fenced through the window and rollback.
2. Stream each stopped `/var/lib/docker/volumes/<app>-data/_data/` into its
   empty local claim. Use only that PVC at `/restore`, no token or routes,
   and the pinned Plex image with its entrypoint replaced by a sleeping
   shell (GNU tar; the Tautulli image has BusyBox tar). Use root for Plex
   and UID/GID/fsGroup 1000 for Tautulli. Set `APP` and `DOCKER_SSH` privately.
   Keep DB files and journals together; omit `/transcode`. Recheck owners,
   modes and xattrs. No xattrs (including ACLs) were found; revise the
   transfer if any appear. Don’t log contents or overlay a partial restore.

   ```bash
   set -euo pipefail
   src="/var/lib/docker/volumes/$APP-data/_data"
   opts=(--same-owner)
   if [[ $APP == tautulli ]]; then
     opts=(--no-same-owner --no-overwrite-dir)
   fi
   ssh -n "$DOCKER_SSH" "sudo -n bash -euo pipefail -c '
     cd -- \"\$1\"
     find . -mindepth 1 -maxdepth 1 -print0 | tar --numeric-owner --null -T - -cpf -
   ' bash '$src'" |
     kubectl -n "$APP" exec -i "restore-$APP" -- \
       tar --numeric-owner --same-permissions "${opts[@]}" -C /restore -xpf -
   ```

   Omit the `.` entry: `--no-overwrite-dir` alone can still attempt to set
   its timestamp. VolSync also keeps the destination root owner/mode.
   For Plex, set the root to `1000:1000` / `0755` with the root helper. For
   Tautulli keep the formatted mount root (typically `0:1000` / `2775`);
   require group 1000, group write/traverse and setgid from `fsGroup`, not
   Docker’s root UID. Check writes as 1000:1000. Restic restore can lose
   directory setgid; no source child directories had it, so don’t add it to
   them for parity. Check children’s types, owners, modes and links, plus
   equal nonempty file digests from each stopped root with GNU tools:

   ```bash
   find . -type f -print0 | sort -z | xargs -0r sha256sum --zero | sha256sum
   ```

   Compare `PRAGMA integrity_check;` on both sides. Use the bundled `Plex
   SQLite` on both DBs under `Library/Application Support/Plex Media
   Server/Plug-in Support/Databases/`; compare `library_sections`,
   `metadata_items`, `media_parts` and `metadata_item_views` in the library
   DB, and compare `session_history` and `users` in `tautulli.db`. Compare
   Plex identity by equality only. Stop on mismatch. Remove both helpers.
3. Disable Plex hardware decode/encode on the target config
   (`HardwareAcceleratedCodecs=0`, `HardwareAcceleratedEncoders=0`); leave
   CPU video transcoding enabled and scratch at `/transcode`. Keep secure
   connections Preferred, the existing 02:00–05:00 window, and no network
   exemptions from auth. **Immediately before setting Plex to one replica,
   recheck Docker Plex is stopped and cannot be recreated.** Recheck both
   conditions after **any** docker-host restart while cluster Plex is up.
   If fencing is uncertain, do not start or keep the target running.
4. In this same window, add HTTPS `443` to `TCP` and the
   `${TS_CERT_DOMAIN}:443` handler in `friends-media/workload.yaml`, proxying
   `http://plex.plex.svc.cluster.local:32400`. Add paired Plex ingress and
   device egress on TCP 32400 using the existing endpoint labels. Grant TCP
   443 to the same intended recipients on the exact device; keep Seerr 8443
   unchanged. Set Plex’s `ADVERTISE_IP` to the existing HTTPS URL plus
   `https://<actual-serve-fqdn>:443`. Sync that full comma-separated value
   from `home-kubernetes/plex/custom-connections` via an ExternalSecret and
   `valueFrom.secretKeyRef`; don’t commit the FQDN or add a claim token.
   The pinned entrypoint replaces `customConnections` from that env var.
5. Activate Plex, check identity and counts, switch the three Kubernetes
   callers to the Service URL, then activate Tautulli. Require a completed
   backup of real state and an **offline** restore before handing over traffic. Verify Arr callbacks,
   Seerr sync/request, Tautulli WebSocket/history, and real recipient Plex
   discovery, playback and seek. If recipient playback fails, fix it in the
   window or roll back. List `route.yaml` per app only when ready; test HTTPS
   and redirects with `/usr/bin/curl --resolve` on the Mac before changing
   DNS per the [gateway runbook](runbooks/gateways.md). Check intended clients
   and denials, forced CPU playback, bitrate, Relay and LAN/WAN classification.
   Do not widen auth to compensate for proxy addresses.

## Backups and rollback

VolSync snapshots Plex at 18:30 UTC and Tautulli at 18:35 UTC after activation.
The whole config snapshot with matching SQLite journals is crash-consistent,
not a clean application checkpoint. Verify restored integrity and content.
Keep Plex’s 133 MiB cache in the backup; library metadata is not disposable.
Keep transcodes on disk-backed `emptyDir`. Don’t back up Tailscale state here.

Freeze activity. Remove the new routes and Plex Serve handler/grant, return
Kubernetes writers to zero in Git and wait for pod termination. Keep a cold
target copy. Restore Docker DNS and caller URLs. Confirm Seerr’s Docker TCP
443 exception is present **before** restoring its Docker HTTPS URL; restore
the rule first if retired. Start Docker Plex then Tautulli, and test DNS/TLS,
Seerr sync and actual playback before reopening requests. Untouched Docker
volumes lose new watch progress, library and settings changes, and Tautulli
history. Rolling back Seerr also loses new requests/settings. Keeping those
writes needs a verified cold reverse-copy of compatible state and reverting
Service URLs and advertisements. Never run both Plex identities.

[tautulli-dockerfile]: https://github.com/linuxserver/docker-tautulli/blob/v2.19.2-ls257/Dockerfile
[tautulli-init]: https://github.com/linuxserver/docker-tautulli/blob/v2.19.2-ls257/root/etc/s6-overlay/s6-rc.d/init-tautulli-config/run
[sharing]: https://tailscale.com/docs/features/sharing
[users]: https://tailscale.com/docs/manage-users
[roles]: https://tailscale.com/docs/reference/user-roles
[grants]: https://tailscale.com/docs/reference/syntax/grants

SQLite: [do not separate database and journal files](https://www.sqlite.org/howtocorrupt.html).
