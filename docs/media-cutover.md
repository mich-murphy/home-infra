# Seerr, Plex, Tautulli and friends’ access cutover

Use the [shared Git cutover](kubernetes-migration.md#how-one-app-moves).
Move Seerr on its own after the [eight download apps](arrs-cutover.md),
then move Plex and Tautulli. Keep Jellyfin on Docker with QSV and port
8096 until its move is approved. Audit saved direct URLs before changing DNS.

## Prepare Plex and Tautulli storage and rehearse

- `plex/plex-data` is 12 GiB (source 6.65 GiB); `tautulli/tautulli-data` is
  2 GiB (source 422 MiB). Both have been mounted and formatted as ext4;
  verify that each claim binds, has room and is empty before copying.
  Prove `lost+found` is empty before ignoring it. Mount any new or replacement claim once before its first VolSync
  backup; the first copy can start immediately, not at the cron time. Check
  both backup ExternalSecrets are Ready. Plex uses the privileged mover
  without `fsGroup`; Tautulli's mover runs as `1000:1000`.
- Verify NFS readability at `/data/media` and `/data/music` as `1000:1000`.
  Both are read-only; never copy or change ownership on NFS.
- Using the pinned images and the committed security and probe settings with
  disposable storage and no internet egress, both apps reached Ready,
  stopped cleanly and restarted on the same data. Tautulli stopped in 1 s;
  Plex in 12–17 s and retained its throwaway identity. The Plex Transcoder
  only ran with `-version`. Never boot a copy of production Plex as a rehearsal.
- Leave `TMPDIR` unset; Tautulli's Python uses `/tmp`. Both SQLite runtimes
  completed `VACUUM` on disposable 300 MiB databases: Tautulli via Python and
  Plex via `Plex SQLite` as `plex` (UID 1000). Tautulli reached its 320 MiB
  limit without an OOM kill. On a copy of the real data, with egress blocked,
  it started and peaked at 257 MiB. Measure Plex’s memory and playback with real state during activation.
- Still require representative concurrent CPU transcodes, scanning, scratch
  use, and backup overlap. Require no stalls or OOMs and the
  [C3 memory gate](kubernetes-migration.md#acceptance-criteria). For further
  rehearsal use fresh disposable data, block internet egress and use only a
  local port-forward. Remove disposable pods before restoring real state.

## Seerr cutover

Keep Plex and Tautulli on Docker during this window. Stage Seerr at zero
without a route or scheduled backup source. Seerr’s `route.yaml` and
`ReplicationSource` are listed separately from the replica setting; remove
them from staging in Git while keeping the backup ExternalSecret. Check the
claim, secret and absence of active movers.

1. Prepare activation for Seerr only: start the app, list its route and
   enable the backup schedule. Keep its Docker service in
   [`docker/plex/compose.yml`](../docker/plex/compose.yml) with
   `profiles: [rollback]`. Dropping it from the shared file would let a
   Portainer redeploy delete the stopped container. Remove Seerr’s active
   `Host(...)` rule and Docker DNS name in Git. Verify default Compose still
   includes Plex and Tautulli but not Seerr. Add the `home_lan` mapping for
   Seerr without touching download DNS or peer forwarding.
2. With CI green, freeze requests and notifications. Fence and stop only
   Docker Seerr. Copy `seerr-data` (`/app/config` in the app) to the cluster
   claim as UID/GID 1000. Use the [restricted restore helper and parity checks](arrs-cutover.md#restore-and-compare-state).
   Compare SQLite integrity, counts and hashes before editing the copy. Keep
   the original state and remove the helper before startup.
3. In the restored copy, change `http://plex:32400` to
   `https://plex.local.elmurphy.com:443` with TLS enabled. Keep the Plex
   association, libraries and credentials. Change `http://radarr:7878`
   to `http://radarr.arrs:7878` and `http://sonarr:8989` to
   `http://sonarr.arrs:8989`. Do not change the selected media-server type.
   Keep the scoped Docker TCP 443 rule for Plex; do not add a Docker to
   cluster proxy or widen Traefik access.
4. Merge activation. Check both gateways, a fresh backup, Plex sync and a
   controlled request to each Arr. Verify the private recipient path below.
   Switch only Seerr’s router record (`10.77.80.10`) and public A record
   (`10.77.80.11`), then reopen requests.

**Rollback:** close requests and remove the cluster route and scheduled
backup through the shared Git revert. Keep a cold copy of valid cluster data.
The old Docker Seerr uses Docker Radarr and Sonarr, not the cluster Services.
Do not reopen or restart it as a working fallback while those Docker apps
are stopped. Keep requests closed and fix forward, or coordinate the
[download group rollback](arrs-cutover.md#roll-back) before restarting
Docker Seerr and restoring its DNS. A retained Docker copy loses new
requests and settings. Leave Plex and Tautulli running throughout.

### Seerr-only sharing device

**Settle identity before starting `friends-media`.** A tagged machine cannot
be shared with outside users. Sharing quarantine restricts calls into the
recipient’s tailnet, not access to the home tailnet granted to the device’s
user. An inbound grant to the device cannot cancel the owner’s outbound
source grants; blocking tailnet IPs in pod policy does not prove the
Tailscale daemon cannot use its granted reachability over relays.

Use an existing untagged user identity **only if** its effective grants
already allow no outbound tailnet access. Otherwise use a separate restricted
member if the plan permits; otherwise defer. Non-admin is not an isolation
boundary: check wildcard, member and group grants for the actual identity
against other devices, subnet/gateway addresses and admin services. Do not
invite the recipients into the tailnet. Get owner approval for the identity
and any policy change. See [sharing][sharing], [user management][users],
[roles][roles] and [grants][grants].

1. Enable and verify MagicDNS and tailnet HTTPS first. Confirm Alloy still
   runs the rule verified on `tailnet-router`, including its `friends-media`
   selector. Verify its log exclusion with harmless output after enrollment.
   See [the log exception](runbooks/monitoring.md#tailscale-logs).
2. With owner approval set `friends-media` to one in Git and enroll as the
   agreed user, without tags, an auth key, subnet routes, an exit node or
   Funnel. Enroll privately without restarting the router or node. Protect
   the state PVC. If lost, revoke the old device before sharing its replacement.
3. An authorized tailnet admin shares only this device with the intended
   recipients, with TCP 8443 only. Send the actual
   `https://<serve-fqdn>:8443/` privately; its name can appear in certificate
   transparency. Keep Seerr sign-in. Device Ready does not prove safe grants,
   HTTPS or a working backend. Test that the device identity cannot reach
   unrelated tailnet devices, gateways or admin services. Check effective
   grants, including broad grants, before sharing. Once Seerr is up, check
   real TLS, a recipient sign-in and request, and denial to uninvited users
   and unrelated ports. Check identity across an approved restart of only
   this device. Defer Seerr if the handoff is not ready. A failed handoff
   does not require rolling back the eight download apps.

## Plex and Tautulli cutover window

Radarr, Sonarr and cluster Seerr reach Docker Plex via
`https://plex.local.elmurphy.com:443`. Docker Tautulli uses `http://plex:32400`
on the bridge; 32400 is not a host port. After Plex moves, set all four
callers to `http://plex.plex.svc.cluster.local:32400`. Set Tautulli’s URL
manually and check discovery does not overwrite it. Keep Radarr/Sonarr’s
Docker HTTPS path for Jellyfin and Seerr’s Plex path through rollback.
Leave Seerr’s Arr connections and library associations intact.

**Friends lose Plex when Docker Plex stops**, even if the old share remains.
Schedule that outage and prepare the replacement before stopping Plex. If
its recipient, grant or private advertisement isn’t ready, defer Plex and
keep Tautulli on Docker. The shared device remains Seerr-only until this window.

1. Pause imports, notifications and Seerr work. Apply the shared Docker
   fence. Stop Tautulli, then use `docker stop --timeout 60 plex` on Docker.
   Check the exit status and logs for clean shutdown. Do not copy after a
   forced or unverified stop.
2. Use the [restore helper](#restore-helper-and-cold-copy) to copy the exact
   stopped state. Compare it [offline](#offline-parity) before edits. While
   the helpers are still mounted, disable Plex hardware decoding/encoding
   (`HardwareAcceleratedCodecs=0`, `HardwareAcceleratedEncoders=0`) in the
   **target** preferences. The live file sets neither, so add both attributes.
   Leave CPU video transcoding on and scratch at
   `/transcode`; preserve Preferred secure connections, the 02:00–05:00
   window and authentication (no network exemptions). Remove the helpers.
3. Prepare TCP 32400 egress from `friends-media` and matching Plex ingress,
   using the same endpoint labels as the policy files. Prepare the exact-device
   recipient TCP 443 grant but **keep the Plex HTTPS handler absent**. Keep
   Seerr HTTPS 8443 and its policy unchanged. Set Plex `ADVERTISE_IP` to the
   existing HTTPS hostname plus `https://<actual-serve-fqdn>:443`, from the
   full comma-separated `home-kubernetes/plex/custom-connections` field via
   an ExternalSecret and `valueFrom.secretKeyRef`. Don't commit the FQDN or
   add a claim token. The image writes this to `customConnections`.
4. With both Kubernetes writers still at zero, complete the [real-state
   backup and offline restore](#prove-the-real-state-backups). **Do not list
   either route or add the Plex Serve handler until both restores pass.**
   Immediately before setting Plex to one, confirm Docker Plex is stopped
   and cannot be recreated; recheck after **any** docker-host restart while
   cluster Plex is up. If fencing is uncertain, don't run the target.
5. Merge the activation PR for both apps, routes and schedules. Check Plex
   identity and counts, then check all four callers use its Service URL.
   Verify Arr callbacks, Seerr sync/request and Tautulli WebSocket/history.
   Only now add HTTPS `443` to
   Serve `TCP` and `${TS_CERT_DOMAIN}:443` with proxy
   `http://plex.plex.svc.cluster.local:32400`. Confirm the intended TCP 443
   grant, real recipient TLS, Plex discovery/playback/seek, and denials. Fix
   failures in the same window or roll back. Keep Seerr 8443 unchanged.
6. Check HTTPS and redirects with `/usr/bin/curl --resolve` on both gateway
   addresses. Check the first scheduled backups, then [switch DNS](#plex-and-tautulli-dns).
   Verify intended client paths and denials, CPU playback, bitrate, Relay and
   LAN/WAN classification. Don't widen auth to compensate for proxy addresses.
7. After acceptance, resume the paused jobs, notifications, Seerr sync and
   normal Seerr request flow.

### Restore helper and cold copy

Use a formatted empty claim for each copy. Prove `lost+found` is an empty
directory before ignoring it. Substitute
`APP` (`plex` or `tautulli`) and `CLAIM` (the exact local claim); use only that
PVC, no app command, routes or service account token. This Tautulli variant
is restricted. For Plex, replace `runAsNonRoot` with `false`, set UID and
GID to `0`, omit `fsGroup` and `fsGroupChangePolicy`, and add only
`[CHOWN, DAC_OVERRIDE, FOWNER]` to the container's `capabilities.add` (keep
`drop: [ALL]`). They let the root helper read/write both owners' files and
preserve ownership and mode. Plex's namespace uses baseline. Use the same
shell-only helper on the empty claim for the initial format mount, and later
on the separate restored claim for verification. Never mount both at once.

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: restore-APP
  namespace: APP
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 1000
    fsGroup: 1000
    fsGroupChangePolicy: OnRootMismatch
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: restore
      image: docker.io/plexinc/pms-docker:1.43.6.11212-fa660d0cd@sha256:78be67b5a53da4ca21c9c78614486b9e54a39715f2c4eb558b451c7ff49e02ff
      command: [/bin/sh, -ec, 'test -d /restore; exec sleep 86400']
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: [ALL]}
      volumeMounts:
        - {name: state, mountPath: /restore}
  volumes:
    - name: state
      persistentVolumeClaim: {claimName: CLAIM}
```

Re-audit owners, modes and xattrs; no xattrs (including ACLs) were found.
Revise the transfer if any appear. Stream only the stopped local config,
including SQLite journals, not transcodes or media. The pinned image has
GNU tar. Omitting `.` avoids attempts to write the mount root's timestamp;
`--no-overwrite-dir` alone doesn't. Don't log archive contents. If a transfer
is partial, stop and prepare a new empty, formatted destination before retrying.
The untouched Docker volumes remain authoritative. Never overlay the partial
copy or erase a retained claim just to retry. Set `APP` and `DOCKER_SSH` privately.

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

Allow for the copy in the outage: with real data it took 440 s for Plex and
27 s for Tautulli, before the parity checks.

Set the Plex root to `1000:1000` / `0755` with the root helper. For Tautulli
keep the mount root (typically `0:1000` / `2775`), requiring group 1000,
group write/traverse and setgid from `fsGroup`; check writes as 1000:1000.
Both Docker roots are `1000:1000` / `0755`. VolSync keeps the new root's own
metadata; recheck it on restore. No source child dirs had setgid to preserve.

### Offline parity

Run this Bash block with `APP` set, using GNU tools on each stopped config
root. Compare count and digest, and check child types, modes, owners and
symlink targets without logging paths. Ignore `lost+found` in the metadata comparison only after the block below
proves it is an empty directory. Record a fresh baseline after edits
for the backup proof. An empty or incomplete copy is a failure.

```bash
set -euo pipefail
export LC_ALL=C
if [[ -e ./lost+found || -L ./lost+found ]]; then
  [[ -d ./lost+found && ! -L ./lost+found ]] || exit 1
  found=$(find ./lost+found -mindepth 1 -print -quit) || exit 1
  [[ -z $found ]] || exit 1
fi
case "$APP" in
  plex)
    dbdir='Library/Application Support/Plex Media Server/Plug-in Support/Databases'
    for db in com.plexapp.plugins.library.db com.plexapp.plugins.library.blobs.db; do
      test -f "$dbdir/$db" && test -s "$dbdir/$db" || exit 1
    done
    ;;
  tautulli) test -f tautulli.db && test -s tautulli.db || exit 1 ;;
  *) exit 1 ;;
esac
files=$(find . -type f -printf . | wc -c)
test "$files" -gt 0
printf 'regular files: %d\n' "$files"
find . -type f -print0 | sort -z | xargs -0r sha256sum --zero | sha256sum
```

Require `PRAGMA integrity_check;` to return `ok` on both sides. Use the
bundled `Plex SQLite` on both Plex DBs and compare `library_sections`,
`metadata_items`, `media_parts` and `metadata_item_views` in the library DB.
For `tautulli.db`, compare `session_history` and `users`. Compare Plex
identity by equality only. Check read-only or use a separate disposable copy
of a DB **with** its journals if SQLite needs writable temporary state.
Never boot a restored Plex to check it.

### Prove the real-state backups

After cold parity and target edits, remove the helpers. Keep both apps off.
Use a reviewed Git change to add a temporary manual-only source per claim.
Use a unique `spec.trigger.manual` value and preserve earlier backup points.
Wait for the matching `status.lastManualSync` and a fresh successful
`status.lastSyncTime`. If using this procedure with an active schedule,
first verify the source is idle. Require a sync started after the manual
request; an older run may finish under the new tag. Remove the temporary
source after proof, including on failure. On an active source, remove the
manual value instead; leaving it suppresses the schedule.

Check thin-pool headroom for the separate proof claims, snapshots and mover
caches. Use a fresh `ReplicationDestination` per app and a separate PVC that
refers to it, following the [storage-trial example](../kubernetes/apps/storage-trial/restore.yaml)
and the app's own `backup.yaml`. The table gives the substitutions; the
YAML shows the Plex case. Match the mover resources and security context in
each source. Plex needs its namespace's `volsync.backube/privileged-movers`
annotation and no `fsGroup`, like [Nextcloud](../kubernetes/apps/nextcloud/backup.yaml).
Tautulli uses `runAsNonRoot: true`, UID/GID/fsGroup `1000`,
`fsGroupChangePolicy: OnRootMismatch`, and RuntimeDefault seccomp.

| Namespace | Repository Secret | Restore capacity and PVC request |
| --- | --- | --- |
| `plex` | `backup-plex-data` | `12Gi` |
| `tautulli` | `backup-tautulli-data` | `2Gi` |

```yaml
apiVersion: volsync.backube/v1alpha1
kind: ReplicationDestination
metadata:
  name: cutover-proof
  namespace: plex
spec:
  trigger:
    manual: restore-proof-1
  restic:
    repository: backup-plex-data
    restoreAsOf: "REPLACE_WITH_SOURCE_LAST_SYNC_TIME"
    copyMethod: Snapshot
    volumeSnapshotClassName: app-lvm
    storageClassName: app-lvm
    cacheStorageClassName: app-lvm
    cacheCapacity: 1Gi
    capacity: 12Gi
    accessModes: [ReadWriteOnce]
    moverPodLabels:
      backup.elmurphy.com/mover: "true"
    moverSecurityContext:
      runAsUser: 0
      runAsGroup: 0
      seccompProfile: {type: RuntimeDefault}
    moverResources:
      requests: {cpu: 50m, memory: 128Mi}
      limits: {memory: 384Mi}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: cutover-proof-data
  namespace: plex
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: app-lvm
  dataSourceRef:
    apiGroup: volsync.backube
    kind: ReplicationDestination
    name: cutover-proof
  resources:
    requests:
      storage: 12Gi
```

Set `restoreAsOf` to the just-completed source's RFC3339 `status.lastSyncTime`.
Wait for the destination's matching `status.lastManualSync`, a VolumeSnapshot
in `status.latestImage`, and a Bound PVC. Mount only `cutover-proof-data` in
the shell helper, not in any release. Compare [offline parity](#offline-parity)
with the post-edit cold baseline. After a proof or recovery restore, check
Plex's volume root and reset it to `1000:1000` / `0755` with the root helper
if needed: restic doesn't restore the top folder's metadata. Clean up only
the proof resources after recording the result. If either restore fails, keep
both new traffic paths closed. See the VolSync 0.17.0 [source schema][vsrc],
[destination schema][vdst] and [trigger code][vtrigger].

### Plex and Tautulli DNS

In `ansible/group_vars/routeros.yaml`, remove the two Docker names and add
`plex: media_lan` and `tautulli: home_lan` to `routeros_gateway_apps`. The firewall policy must emit only the gateway
record for each moved app while enabled. Extend the assertions in
`ansible/tests/routeros-firewall-policy.yaml` to expect exactly one 5m
record at each LAN address below, unchanged [download peer NAT](arrs-cutover.md#router-and-peer-forwarding) and no
records for these names with gateways disabled until the revert. Keep the
CI Docker-hostname inventory comparison exact. Check KDS's filtered/public DNS and the owner tailnet,
not just the main Wi-Fi.

| App | Router A record | Public A record for tailnet clients |
| --- | --- | --- |
| Plex | `10.77.80.20` | `10.77.80.21` |
| Tautulli | `10.77.80.10` | `10.77.80.11` |

Set specific public records in the DNS provider, overriding the old Docker
wildcard only for these names. No public DNS provider configuration lives
in this repo. Friends use the shared device's Serve FQDN, not these gateway
addresses. Leave Jellyfin's Docker answers and published 8096 unchanged.
Reverse only the affected DNS entries on rollback; don't disable other
apps' working gateways.

## Backups and rollback

VolSync snapshots Plex at 18:30 UTC and Tautulli at 18:35 UTC.
The whole config snapshot with matching SQLite journals is crash-consistent,
not a clean application checkpoint. Verify restored integrity and content.
Keep Plex’s 133 MiB cache in the backup; library metadata is not disposable.
Keep transcodes on disk-backed `emptyDir`. Don’t back up Tailscale state here.

Use the shared rollback order. Freeze activity and remove the Plex Serve
handler and grant. Keep a cold target copy. Restore caller URLs and confirm
Seerr’s Docker TCP 443 exception before restoring its Docker HTTPS URL.
Start only Docker Plex, then Tautulli, before switching DNS back. Test
DNS/TLS, Seerr sync and playback. Do not redeploy the whole Docker stack:
that could restart Seerr. Untouched Docker
volumes lose new watch progress, library and settings changes, and Tautulli
history. Keeping those writes needs a verified cold reverse-copy of compatible
state and reverting Service URLs and advertisements. Leave the download
apps and Seerr on Talos during Plex/Tautulli rollback.
Never run both Plex identities.

[sharing]: https://tailscale.com/docs/features/sharing
[users]: https://tailscale.com/docs/manage-users
[roles]: https://tailscale.com/docs/reference/user-roles
[grants]: https://tailscale.com/docs/reference/syntax/grants

SQLite: [do not separate database and journal files](https://www.sqlite.org/howtocorrupt.html).

[vsrc]: https://github.com/backube/volsync/blob/v0.17.0/config/crd/bases/volsync.backube_replicationsources.yaml
[vdst]: https://github.com/backube/volsync/blob/v0.17.0/config/crd/bases/volsync.backube_replicationdestinations.yaml
[vtrigger]: https://github.com/backube/volsync/blob/v0.17.0/internal/controller/statemachine/machine.go
