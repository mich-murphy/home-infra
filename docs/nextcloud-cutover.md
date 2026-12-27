# Nextcloud and Collabora cutover

The staged release has four Deployments at `replicas: 0`. Change one controller
at a time in Git and verify the reconciled workloads, not just Flux Ready. Do
not rely on manual scaling with drift detection.

Background jobs run in the web pod's `cron` container, because the storage
driver lets only one pod mount `nextcloud-html`. They start whenever web does,
so **maintenance mode is what holds them back**. Don't assume that it stops a
run already under way: check that no `cron.php` process is left before copying
or stopping dependencies. The scheduler ignores SIGTERM, so the web pod takes
its full 30 s to stop.

`route.yaml` is in the app folder but isn't listed in its Kustomization, so the
staged revision installs no Nextcloud HTTPRoutes. It has no gateway ingress rules.
Do not change DNS, router, or Portainer automation just to stage the release.

## Establish one recovery point

1. Arrange downtime to take a consistent copy even for rehearsal. Block new
   browser, sync, DAV and Office work on all three hostnames at the ingress,
   not just by changing DNS. Verify the fence from LAN and tailnet. Stop
   Portainer redeploys before draining; stop the cron scheduler between runs
   and verify no `cron.php` is running. Finish or explicitly abort in-flight
   uploads and edits, enable maintenance mode, drain requests, then stop web
   and Office. Verify there are no writers or jobs. Capture the PG table counts
   and Redis baseline below **before stopping** either dependency. Stop PG and
   Redis cleanly; verify clean PG shutdown (`pg_controldata`) and no writers.
   At cutover keep the Docker stack disabled without removing its volumes.
   During rehearsal Docker may resume only after the whole consistent copy is
   captured; it must never mount the clone.
2. Snapshot `slow/owncloud` on TrueNAS while stopped. From `docker volume
   inspect`, verify the actual local roots for `nextcloud-html`, `nextcloud-db`,
   and `nextcloud-cache` (normally `/var/lib/docker/volumes/<volume>/_data`).
   For rehearsal the clone commands below take the snapshot in this step.
   Use a root restore helper mounting **only the three correct, empty local
   claims**. Stream each entire stopped volume with GNU tar, preserving dotfiles,
   symlinks, numeric owners, modes, ACLs and xattrs (`--numeric-owner --acls
   --xattrs` both sides, `-p` on extraction, Bash `pipefail`, no `-v` or tracing).
   For HTML use `--exclude='./data/*'` when archiving from the named volume
   itself; keep the empty `data` mountpoint. Never copy from a container's
   `/var/www/html` or traverse, delete, recursively chown or chmod over its NFS
   submount. Preserve the full PG parent directory (including `18/docker`) and
   all Redis files, including the AOF manifest, base, increments and RDB.
   Record one common recovery point and keep its originals untouched. A partial
   copy is not reusable: start over with empty claims.
3. Before any startup or config edits, compare all three trees and the data
   snapshot/clone against their frozen originals. Use
   `python3 scripts/nextcloud-state-parity.py TREE`, with `--html` only for the
   standalone HTML volume. Save only its JSON in a private location; pass it as
   `--expect-json` on the destination. A nonzero exit or differing digest stops
   the move. The script skips an empty `lost+found` at the top of a tree, because
   every new cluster volume has one. On NFS, compare through the same squash mapping and verify ACLs
   separately; on the clone verify UID 33 can create, rename, lock and delete a
   disposable file. The digest checks contents, paths, symlink targets, numeric
   owners and modes, not ACLs, xattrs, times or hard-link relationships. Local
   HTML/config/custom apps need UID 33 access; PG and Redis UID 999 access.
   After local HTML parity passes, stream the regular, readable, nonempty
   `.ncdata` from the frozen source into `config/.restore-ncdata` in the restored
   HTML claim (UID:GID `33:33`, mode `0640`, no logging). Do not generate it
   from the destination data mount. Both web and cron compare it byte-for-byte
   with the mounted marker before executing. Verify that `version.php` and
   installed config are both `35.0.4.3` for the pinned web image, and that
   `config.php`, config fragments and `.htaccess` are intact. Preserve the
   installation identity, encryption material and all secrets. Do not enable
   install hooks or upgrade the image during the migration.
4. Check the stopped PG copy with `pg_checksums --check -D "$PGDATA"` using the
   pinned PostgreSQL image. On startup confirm version, collation, encoding and
   checksum setting match. Compare exact counts for **every** table with the
   source after writers drained and target before web or cron starts. Run this
   on both sides with `psql -XqAt -v ON_ERROR_STOP=1 -h "$socket" -U nextcloud
   -d nextcloud -f -`, using the SQL below as stdin. Use `exec -i` into the PG
   container: Docker socket `/var/run/postgresql`, Kubernetes socket `/tmp`.
   On the operator machine use Bash `set -euo pipefail` and pipe that same
   stdout once into the Python snippet below. Keep diagnostics private. A
   nonzero pipeline exit, unequal digests, or unequal table counts stops the
   move. No table names are printed or saved.

   ```sql
   BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
   SELECT format('SELECT %L, count(*) FROM ONLY %I.%I;',
                 format('%I.%I', nspname, relname), nspname, relname)
     FROM pg_class JOIN pg_namespace ON pg_namespace.oid = pg_class.relnamespace
    WHERE relkind IN ('r', 'p') AND nspname NOT IN ('pg_catalog', 'information_schema')
      AND nspname NOT LIKE 'pg_toast%'
    ORDER BY nspname COLLATE "C", relname COLLATE "C"
   \gexec
   COMMIT;
   ```

   ```bash
   python3 -c '
   import hashlib, sys
   digest = hashlib.sha256()
   rows = 0
   for row in sys.stdin.buffer:
       digest.update(row)
       rows += 1
   if rows == 0:
       sys.exit("no table counts returned")
   print("tables=" + str(rows), "sha256=" + digest.hexdigest())'
   ```

   After draining app writers, record authenticated Redis `INFO persistence`
   and `INFO keyspace` before stopping Redis; keep only the counters and status
   fields. Redis must pass `redis-check-aof` (never `--fix` on the recovery point),
   return authenticated PONG, and report loading off, AOF enabled and write
   status OK. Compare persistence stats and key counts against the source;
   expirations during downtime can change key counts. Investigate differences
   and stale locks; do not flush Redis to make the check pass.

## Rehearse on the clone, not on production

Flux watches `main`. Rehearse through one reviewed PR, and return to staging by
reverting it in a second. The rehearsal PR starts nothing. It makes only these
changes in `kubernetes/apps/nextcloud`:

- `storage.yaml`: rename the PV, its `claimRef`, the PVC and its `volumeName` to
  `nextcloud-data-rehearsal`, and set the NFS path to
  `/mnt/slow/nextcloud-rehearsal/nextcloud-data`. The production pair stays in the
  cluster, because pruning is disabled on it.
- `release.yaml`: rename the `persistence` keys `html`, `database` and `cache` to
  `rehearsal-html`, `rehearsal-database` and `rehearsal-cache`, so that the chart
  creates separate claims. Set `files.existingClaim` to `nextcloud-data-rehearsal`
  and remove both `readOnly: true` lines.
- `network-policy.yaml`: remove the `toCIDRSet` rule from `nextcloud-client`, so
  that the copy has no public egress.

After the merge, verify `.status.lastAppliedRevision` of the
`flux-system/nextcloud` Kustomization matches the reviewed commit and the Helm
release has reconciled. Check the live workloads, bound PVCs/PVs, clone origin
and applied Cilium policies. Require zero replicas, no active
Jobs, no HTTPRoutes or gateway ingress, no public egress, and no production claim
referenced by any rehearsal pod. Do not switch revisions while any rehearsal pods
exist.

Create this one-off Pod only after those checks. It mounts only the three local
rehearsal claims, and has no service-account token and only the cluster's DNS
egress. Verify the actual mounts and policy before streaming a copy. Delete the
Pod and confirm it is gone and its volumes unmounted before starting any app. For
production use a separately reviewed local-only helper with the three production
**local** claims; never add NFS to either helper.

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: nextcloud-rehearsal-restore
  namespace: nextcloud
spec:
  automountServiceAccountToken: false
  restartPolicy: Never
  securityContext:
    runAsUser: 0
    runAsGroup: 0
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: restore
      image: docker.io/library/python:3.13-bookworm@sha256:13fd93ea124518ab0c504b2eabd13e11d22706a958c82c0091b0399f22c2f82f
      command: [sleep, infinity]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: [ALL]
          add: [CHOWN, DAC_OVERRIDE, FOWNER, FSETID]
      resources:
        requests: {cpu: 10m, memory: 64Mi}
        limits: {memory: 256Mi}
      volumeMounts:
        - {name: html, mountPath: /restore/html}
        - {name: database, mountPath: /restore/database}
        - {name: cache, mountPath: /restore/cache}
  volumes:
    - name: html
      persistentVolumeClaim: {claimName: nextcloud-rehearsal-html}
    - name: database
      persistentVolumeClaim: {claimName: nextcloud-rehearsal-database}
    - name: cache
      persistentVolumeClaim: {claimName: nextcloud-rehearsal-cache}
```

### TrueNAS clone

Run as an authorized TrueNAS operator only during the approved freeze, in
Bash with tracing off. These methods and fields were read from TrueNAS 25.10.9
using `midclt call core.get_methods sharing.nfs`. `slow` has altroot `/mnt`,
and the pool root has different ACL properties from `slow/owncloud`. Do not
set an explicit `/mnt` mountpoint. Give the sibling clone the source ACL
properties explicitly and verify the mounted filesystem and both directory ACLs.

```bash
set -euo pipefail
src=slow/owncloud
source_path=/mnt/slow/owncloud
snapshot=$src@nextcloud-rehearsal
clone=slow/nextcloud-rehearsal
export_path=/mnt/slow/nextcloud-rehearsal
node=10.77.20.20
zprop() { zfs get -H -o value "$1" "$2"; }
acl_digest() {
  midclt call filesystem.getacl "$1" | jq -ceS '
    select(.acltype == "NFS4" and (.acl | length > 0)) |
    {acltype, aclflags, uid, gid, acl: [.acl[] | del(.who)]}' | sha256sum | cut -d' ' -f1
}
check_clone() {
  test "$(zpool get -H -o value altroot slow)" = /mnt || return 1
  test "$(zprop origin "$clone")" = "$snapshot" || return 1
  test "$(zprop mountpoint "$clone")" = "$export_path" || return 1
  test "$(findmnt -rn -M "$export_path" -o SOURCE,FSTYPE)" = "$clone zfs" || return 1
  test "$(zprop acltype "$clone")" = nfsv4 || return 1
  test "$(zprop aclmode "$clone")" = restricted || return 1
  test "$(zprop aclinherit "$clone")" = passthrough || return 1
  local root_acl data_acl
  root_acl=$(acl_digest "$export_path") || return 1
  data_acl=$(acl_digest "$export_path/nextcloud-data") || return 1
  test "$root_acl" = "$expected_root_acl" && test "$data_acl" = "$expected_data_acl"
}
query_export() {
  midclt call sharing.nfs.query "$(jq -cn --arg p "$1" '[["path","=",$p]]')"
}
expected_export() {
  query_export "$source_path" | jq -ce --arg path "$export_path" --arg node "$node" '
    if length == 1 and .[0].enabled and (.[0].mapall_user // "") != ""
      and (.[0].mapall_group // "") != "" and (.[0].maproot_user // "") == ""
      and (.[0].maproot_group // "") == "" then
      .[0] | {mapall_user, mapall_group, security} +
      {path: $path, hosts: [$node], networks: [], ro: false, enabled: true,
       expose_snapshots: false}
    else error("unexpected source export or squash settings") end'
}
check_export() {
  query_export "$export_path" | jq -e --argjson id "$export_id" --argjson want "$share" '
    length == 1 and .[0].id == $id and
    (.[0] | {path, hosts, networks, ro, enabled, expose_snapshots,
             mapall_user, mapall_group, security}) == $want and
    (.[0].maproot_user // "") == "" and (.[0].maproot_group // "") == ""' >/dev/null
}
```

In that shell, verify source and reserve only unused names. Record the two ACL
hashes and returned export ID in the recovery record; never print the squash
identities or ACL entries. Do not proceed if any check fails.

```bash
test "$(zpool get -H -o value altroot slow)" = /mnt
test "$(findmnt -rn -M "$source_path" -o SOURCE,FSTYPE)" = "$src zfs"
test "$(zprop acltype "$src")" = nfsv4
test "$(zprop aclmode "$src")" = restricted
test "$(zprop aclinherit "$src")" = passthrough
query_export "$export_path" | jq -e 'length == 0' >/dev/null
test ! -e "$export_path"
expected_root_acl=$(acl_digest "$source_path")
expected_data_acl=$(acl_digest "$source_path/nextcloud-data")
share=$(expected_export)
zfs snapshot "$snapshot"
zfs clone -o acltype=nfsv4 -o aclmode=restricted -o aclinherit=passthrough "$snapshot" "$clone"
check_clone
export_id=$(midclt call sharing.nfs.create "$share" 2>/dev/null | jq -er '.id | numbers')
check_export
printf 'root_acl=%s data_acl=%s export_id=%s\n' "$expected_root_acl" "$expected_data_acl" "$export_id"
```

### Test and remove the rehearsal copy

Start PG in Git and compare all table counts, then start Redis and compare
persistence. Start Office, then web **in maintenance mode**. Verify restored
version and config, no pending upgrade, immutable input digests before start,
and the expected HTML changes after start (restore marker and entrypoint lock).
Turn maintenance off only on the restored copy with routes still absent.
Use `kubectl -n nextcloud port-forward --address 127.0.0.1 svc/nextcloud 8080:80`
and, if needed, forward `svc/nextcloud-office` locally to 9980. Use only approved
test credentials and files. This can check HTTP/authentication and internal
Service behavior, but not canonical HTTPS browser editing, Gateway redirects or
WebSockets, LAN/tailnet attribution or end-to-end client sync. Use approved
isolated TLS access for those tests or carry them forward as unverified, not as
passed. No rehearsal route may use production hostnames. Test 15% available
node memory without OOM kills under concurrent work on the resized node. Background
jobs start when maintenance goes off; the copy has no public egress.

When done, fence testers, re-enable maintenance, wait for any `cron.php` run to
finish, and reconcile to zero in Git. Verify no pods, Jobs, helpers or
mounts. Submit the return-to-staging PR, check the reconciled revision, and
remove only the matched rehearsal claims/volumes. Verify the node no longer
mounts the clone. On TrueNAS, reuse the functions and constants above and set
`expected_root_acl`, `expected_data_acl` and `export_id` to the values recorded
at creation. If the mapping or any identity check changed, stop for review.

```bash
share=$(expected_export)
check_clone
check_export
midclt call sharing.nfs.delete "$export_id" | jq -e '. == true' >/dev/null
query_export "$export_path" | jq -e 'length == 0' >/dev/null
check_clone
zfs destroy "$clone"
```

The snapshot on `slow/owncloud` is **not** removed by rehearsal cleanup. Leave
it intact until the owner separately approves its removal.

## Move production

Repeat the freeze with fresh cold copies, a new cutover snapshot and production
claims. Never reuse rehearsal state. Keep Docker and client ingress fenced.
Only with Docker stopped, change both production data mounts to writable in
Git. Don't merge the activation PR yet. Start PG, compare
all table counts, start Redis and check its load, then start Office and web in
maintenance mode. Verify the merged config and these stored Office settings:

| Setting | Docker value and required Kubernetes value |
| --- | --- |
| `wopi_url` (server discovery) | `http://nextcloud-office:9980` — unchanged |
| `wopi_callback_url` (Office to web) | `http://nextcloud` — unchanged |
| `public_wopi_url` (browser) | `https://office.local.elmurphy.com` — unchanged |
| `wopi_allowlist` | Empty/unset today — unchanged; validate WOPI proof, don't disable it |

`TRUSTED_PROXIES` moves from the Docker proxy subnet to the single observed
Cilium router IP, `10.244.0.49/32`. Before opening access and after **any node
or Cilium change**, check `kubectl -n kube-system exec ds/cilium -- cilium-dbg
status --verbose` for the current router/Proxy Status IP and compare it with
an actual connection's source at the backend. If it differs, keep access
fenced, update Git, reconcile, and recheck. Do not widen trust to the pod CIDR:
Office connects directly. Check effective proxy settings and LAN/tailnet
attribution and rejection of forged forwarding headers. Keep trusted domains,
public HTTPS overwrites, Redis/PG Service names and the cron mode.

While clients are still fenced, verify config/version and turn maintenance off
**only on Kubernetes**. Background jobs start then and write to the database and
files, so treat this as the start of production writes. Test via the localhost forwards above. When these
checks pass and the owner approves, merge the reviewed activation PR. It lists
`route.yaml` in the Kustomization, and adds this ingress rule to `nextcloud-web`
on port 80 and to `nextcloud-office` on port 9980:

```yaml
- fromEntities: [ingress]
  toPorts:
    - ports:
        - {port: "80", protocol: TCP}
```

Keep ordinary clients fenced on
both DNS planes while approved testers verify canonical TLS, access controls,
WOPI edit/save/reopen, sync, DAV, large uploads/resume and WebSockets. A DNS
change alone does not fence a client that knows the gateway address. If a
selective test fence is unavailable, stop and agree an access test window with
the owner. Then switch all three names together in router and public DNS,
and verify client access. Confirm that scheduled `cron.php` runs complete as
UID 33. Don't upgrade until the move is accepted.

## Roll back and back up

Fence both client paths and Portainer redeploys first. Drain sessions,
enable maintenance and wait for any `cron.php` run to finish. Commit
web/Office to zero and revert the activation PR to remove routes and gateway
ingress. Capture PG table and Redis baselines, then stop PG/Redis at zero.
Verify actual termination and no NFS writers. Preserve a separate matching
Kubernetes cold copy and snapshot before any restore.

**Never pair an old database with newer files.** Either transfer a newly
quiesced, verified matching state to Docker, or obtain owner approval to restore
the complete original recovery point, including its files snapshot. Restoring
the old point loses subsequent uploads, edits, versions, deletions, shares
and metadata unless separately recovered. Do not overwrite the newer copy.

Keep Docker's Traefik access fenced as well. For example, use an approved
Compose override setting `traefik.enable=false` on web and Office during
private testing. Start `nextcloud-postgres`, `nextcloud-redis`,
`nextcloud-office`, then `nextcloud` explicitly, checking each in order; use
`docker compose up -d --no-deps SERVICE` for each, **not** the entire stack.
Keep maintenance on for restore checks. After restoring older data run
`occ maintenance:data-fingerprint` before reconnecting clients; do not change it
for an identical transfer. A file scan cannot replace DB recovery. Disable
maintenance only on Docker with ingress still fenced. Test through an approved
localhost SSH forward to the Docker backend, not a shared route; the same
HTTPS/Gateway test limits apply. Then restore Docker routing and both DNS
planes, check them, open clients, and start `nextcloud-cron` separately and
last. Restore normal Portainer automation only after the rollback is accepted.

Retained claims and a local clone aren't backups. Before cutover prove an
independent off-site restore of a matching quiesced PostgreSQL backup, HTML
including config/custom apps and keys, and TrueNAS data snapshot including
ACLs; include Redis persistence or a tested documented recovery plan for
sessions and locking.

VolSync backs up the three local volumes nightly from 13:45 UTC, before TrueNAS
uploads the data at 01:00 local time. The backup Pods run as root with
`CHOWN`, `DAC_OVERRIDE` and `FOWNER`, because these volumes hold files of several
owners and an `fsGroup` could change their modes.

Restore tests with dummy files kept contents, owners and modes, with two exceptions:

- **A volume's top folder keeps the new volume's owner and mode.** After a restore,
  and before starting any app, set them from a root helper Pod. Don't use `-R`.
  The Docker values are:

  | Volume | Owner | Mode |
  | --- | --- | --- |
  | `nextcloud-html` | `33:33` | `1777` |
  | `nextcloud-database` | `999:999` | `1777` |
  | `nextcloud-cache` | `999:999` | `755` |

- **A folder's setgid bit is lost.** The Docker volumes don't use setuid or setgid
  bits, or extended attributes. Check again if that changes.

The volume snapshots and the data
upload aren't taken at the same moment, so changes in between can leave them
mismatched. Before cutover, add maintenance mode around both, or get the owner to
accept that gap.
