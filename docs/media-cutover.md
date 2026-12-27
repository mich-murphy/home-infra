# Plex, Tautulli and friends’ access cutover

Plex, Tautulli and `friends-media` are staged at zero replicas with no new
routes. Plex and Tautulli have nightly VolSync sources and ExternalSecret
health checks. Keep Jellyfin on Docker with QSV, its existing DNS and
published 8096 until the owner approves the GPU move. Audit saved direct
URLs before changing DNS; the live socket sample did not establish which
clients use them.

## Prepare storage and rehearse

- `plex/plex-data` is 12 GiB (source 6.65 GiB); `tautulli/tautulli-data` is
  2 GiB (source 422 MiB). Both have been mounted and formatted as ext4;
  each volume root was `0:0` / `0755` with only `lost+found`. Verify claims
  bind, have room, and are still empty apart from `lost+found` before the
  copy. Mount any new or replacement claim once before its first VolSync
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
  it started and peaked at 257 MiB. Plex's real-state memory and playback
  capacity are unverified.
- Still require representative concurrent CPU transcodes, scanning, scratch
  use, and backup overlap. Require no stalls or OOMs and the
  [C3 memory gate](kubernetes-migration.md#acceptance-criteria). For further
  rehearsal use fresh disposable data, block internet egress and use only a
  local port-forward. Remove disposable pods before restoring real state.

## Seerr-only device and the first wave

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
invite the recipients into the tailnet. The owner has not chosen an identity
or approved a policy change. See [sharing][sharing], [user management][users],
[roles][roles] and [grants][grants].

1. Enable and verify MagicDNS and tailnet HTTPS first. Confirm Alloy still
   runs the rule verified on `tailnet-router`, including its `friends-media`
   selector. The friends pod has not run, so verify its exclusion with
   harmless output after enrollment. Never emit a login link for this test.
   See [the log exception](runbooks/monitoring.md#tailscale-logs).
2. With owner approval set `friends-media` to one in Git and enroll as the
   agreed user, without tags, an auth key, subnet routes, an exit node or
   Funnel. Read login links privately using direct pod logs; don't restart
   the router or the node. Protect the state PVC. If lost, revoke the old
   device before granting access to its replacement.
3. An authorized tailnet admin shares only this device with the intended
   recipients, with TCP 8443 only. Send the actual
   `https://<serve-fqdn>:8443/` privately; its name can appear in certificate
   transparency. Keep Seerr sign-in. `/readyz` proves neither HTTPS nor the
   backend. Once Seerr is up, require real TLS validation and a recipient
   login/request, and check denial to uninvited users and unrelated ports.
   Check identity persistence across an approved restart of **this device
   only**. If the handoff cannot be arranged, defer the **whole first wave**.
   If it fails after activation, fix it inside the window or
   [roll back the dependent apps together](arrs-cutover.md#roll-back).
   Never restart Docker Seerr alone while Docker Radarr and Sonarr are stopped.

Move Arrs and Seerr first using [their runbook](arrs-cutover.md). Leave Plex,
Tautulli and Jellyfin on Docker during that wave. Cluster DNS points the
Docker HTTPS names at Traefik; Plex `/identity` and Jellyfin `/health`
returned 200 from a restricted pod, while Seerr and Tautulli returned 403.
Do not widen Traefik or add a proxy, NodePort or gateway exception.

During that wave Radarr, Sonarr and Seerr use
`https://plex.local.elmurphy.com:443` via Docker Traefik and the existing
Docker-LAN TCP 443 rule. Docker Tautulli stays on `http://plex:32400` on the
Docker bridge; 32400 isn't a host port. There is no staged Docker-to-cluster
path. After Plex moves all four callers use
`http://plex.plex.svc.cluster.local:32400`. Set Tautulli's URL manually and
check discovery doesn't overwrite it. Keep Radarr/Sonarr's Docker 443 rule
for Jellyfin and Seerr's through the Plex rollback window. Leave Seerr's
`radarr.arrs:7878` and `sonarr.arrs:8989` integrations, credentials and
library associations intact.

## Plex and Tautulli cutover window

**Friends lose Plex when Docker Plex stops**, even if the old share remains.
Schedule that outage and prepare the replacement before stopping Plex. If
its recipient, grant or private advertisement isn’t ready, defer Plex and
keep Tautulli on Docker. The shared device remains Seerr-only until this window.

1. Pause imports, notifications and Seerr requests/sync. Privately record
   the two Docker containers' original restart policies (including retry
   counts) and service-specific Portainer/automation settings. Disable them.
   Confirm zero target pods, unlisted routes and no Plex Serve handler. Stop
   Docker Tautulli, then use `docker stop --timeout 60 plex` on the Docker
   host. Production Plex shutdown time is unmeasured; 60 s is a starting
   allowance, not a guarantee. Check the exit status and private shutdown
   logs to confirm Plex exited cleanly, not by SIGKILL or OOM. Do not copy
   after a forced or unverified stop. Keep both stopped for the cold copy.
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
5. Start Plex, check identity and counts, switch the three Kubernetes callers
   to the Service URL, then start Tautulli. Verify Arr callbacks, Seerr
   sync/request, and Tautulli WebSocket/history. Only now add HTTPS `443` to
   Serve `TCP` and `${TS_CERT_DOMAIN}:443` with proxy
   `http://plex.plex.svc.cluster.local:32400`. Confirm the intended TCP 443
   grant, real recipient TLS, Plex discovery/playback/seek, and denials. Fix
   failures in the same window or roll back. Keep Seerr 8443 unchanged.
6. List each app's `route.yaml` when ready. Check HTTPS and redirects with
   `/usr/bin/curl --resolve` on the Mac, then [switch DNS](#plex-and-tautulli-dns).
   Verify intended client paths and denials, CPU playback, bitrate, Relay and
   LAN/WAN classification. Don't widen auth to compensate for proxy addresses.
7. After acceptance, resume the paused jobs, notifications, Seerr sync and
   normal Seerr request flow.

### Restore helper and cold copy

In an approved window, use a formatted claim empty apart from `lost+found`
for each copy. Substitute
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
symlink targets without logging paths. Ignore only the filesystem-created,
empty `lost+found` in the metadata comparison. Record a fresh baseline after edits
for the backup proof. An empty or incomplete copy is a failure.

```bash
set -euo pipefail
export LC_ALL=C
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

After the cold copies and target edits, with the apps stopped and helpers
removed, wait for both `ReplicationSource` objects (`plex-data`,
`tautulli-data`) to be idle, with no sync or cleanup in progress. Record
both previous `status.lastSyncTime` values. Away from the scheduled runs,
set a fresh `spec.trigger.manual` value for each source in Git. Keep the
schedule in the file; manual takes precedence. Observe a fresh
`status.lastSyncStartTime` after the edits and the trigger, then require its
matching `status.lastManualSync` and a successful `status.lastSyncTime` newer
than the recorded one. A pre-existing scheduled
sync can finish under the new manual tag; don't count it as a fresh copy.
Keep both apps stopped and retain the offline parity check. Remove `manual`
from both sources in Git after the proof, **also on failure or abandonment**:
a leftover manual value suppresses the nightly schedule.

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

Use the [first-wave RouterOS pattern](arrs-cutover.md#first-wave-router-and-dns).
In `ansible/group_vars/routeros.yaml`, keep the Docker inventory list for
fallback and add `plex: media_lan` and `tautulli: home_lan` to
`routeros_gateway_apps`. The firewall policy must emit only the gateway
record for each moved app while enabled. Extend the assertions in
`ansible/tests/routeros-firewall-policy.yaml` to expect exactly one 5m
record at each LAN address below, unchanged first-wave peer NAT and the
Docker fallback when disabled. Keep the CI Docker-hostname inventory
comparison exact. Check KDS's filtered/public DNS and the owner tailnet,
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

Freeze activity. Remove the new routes and Plex Serve handler/grant, return
Kubernetes writers to zero in Git and wait for pod termination. Keep a cold
target copy. Restore Docker DNS and caller URLs. Confirm Seerr’s Docker TCP
443 exception is present **before** restoring its Docker HTTPS URL; restore
the rule first if retired. Start only Docker Plex then Tautulli, and test
DNS/TLS, Seerr sync and actual playback. Once both Docker containers are
healthy and both cluster Deployments are confirmed at zero, restore the
recorded restart policies and automation for just those two services.
Don't redeploy the whole Docker stack: that could restart an already moved
Seerr. Only then reopen requests. Untouched Docker
volumes lose new watch progress, library and settings changes, and Tautulli
history. Keeping those writes needs a verified cold reverse-copy of compatible
state and reverting Service URLs and advertisements. If the Arrs/Seerr wave
also needs rolling back, follow [its whole-wave rollback](arrs-cutover.md#roll-back).
Never run both Plex identities.

[sharing]: https://tailscale.com/docs/features/sharing
[users]: https://tailscale.com/docs/manage-users
[roles]: https://tailscale.com/docs/reference/user-roles
[grants]: https://tailscale.com/docs/reference/syntax/grants

SQLite: [do not separate database and journal files](https://www.sqlite.org/howtocorrupt.html).

[vsrc]: https://github.com/backube/volsync/blob/v0.17.0/config/crd/bases/volsync.backube_replicationsources.yaml
[vdst]: https://github.com/backube/volsync/blob/v0.17.0/config/crd/bases/volsync.backube_replicationdestinations.yaml
[vtrigger]: https://github.com/backube/volsync/blob/v0.17.0/internal/controller/statemachine/machine.go
