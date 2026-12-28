# Immich cutover

The staged revision has four zero-replica controllers, no route, API worker
only, and one read-only photo mount. Change each `replicas` value in Git;
suspension and hand-scaling are not stops. Wait for actual pod termination.
Never delete the namespace, release or photo claim to stop Immich.

## Prepare and rehearse

- Add 1Password `home-kubernetes/immich`, field `password`, using the existing
  Docker database password. Confirm `ExternalSecret/immich` is Ready. Restore
  app settings from PostgreSQL; the ML URL alone is overridden to the ClusterIP
  Service. Resize the node before starting any workload. DB steady probes use
  Miniflux's 10-second cadence. Startup budgets are five minutes for DB and
  six for server/ML inside the 10-minute Helm timeout; measure cold startup
  before increasing them. Manual restore runs after DB startup, outside Helm.
- Seed the 5 GiB ML claim from the existing Docker model cache before starting
  ML, using a temporary restricted copy helper and preserving readability and
  ownership for UID/GID 1000. Keep revision `main`. Rehearsal ML has no HTTPS
  allowance; the API can reach only DB, Valkey, ML and cluster DNS. Do not
  change the Docker proxy for rehearsal.
- Use a matching snapshot and dump or a short source freeze with the server
  stopped; keep the source DB running for dump and parity. Do not compare a
  changing tree. Docker can resume after the frozen source report is complete
  and the destination has been checked, or while the rehearsal uses an
  immutable photo snapshot through a separate read-only claim.
- For inspection, use a temporary restricted Pod in `immich`: UID/GID 1210,
  RuntimeDefault seccomp, all capabilities dropped, no privilege escalation,
  read-only root, photo claim mounted once read-only, private `emptyDir` for
  reports, no Secrets, no service account token, no backup-mover label, and a
  pod-selecting Cilium deny-all ingress and egress policy. Run the checker via
  authenticated `kubectl exec`, not a Service. Verify the mount is `ro` in
  `/proc/self/mountinfo`. Remove the inspector when its reports are retrieved.

### Restore and prove parity before starting the API

Use Bash with `set -euo pipefail`, `umask 077`, no tracing, and owner-only
storage outside Git. Use a separate working directory and a fresh absolute
0700 report directory outside **both** photo trees. The report directories may
be on different machines; transfer only the reports for the comparison.
Keep errors private. Never record the SQL inventory stream to a file or screen.

While the source is frozen, record the recovery point (photo snapshot and DB
capture time), take the source report using the checker below, then create a
verified plain dump in the same preflighted private directory:

```bash
set -euo pipefail
umask 077
checker source --check-output
cd -- "$REPORT_DIR"
source_dump() {
  sudo docker exec immich-postgres sh -ec \
    'exec pg_dump --clean --if-exists -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
}
source_dump | gzip > immich.sql.gz.partial
gzip -t immich.sql.gz.partial
mv immich.sql.gz.partial immich.sql.gz
sha256sum immich.sql.gz > immich.sql.gz.sha256
```

Start only the cluster DB through Git. Confirm the chosen claim and that the
DB has never been initialized by Immich. Check checksums, owner, collation and
preload. After authenticated transfer, run `sha256sum -c immich.sql.gz.sha256`
and `gzip -t immich.sql.gz` before restoring. With `$DB_POD` set to that pod,
apply the [v4.0.1 restore fix][restore] in one transaction. Stop on any failure.

```bash
target_pg() {
  kubectl -n immich exec -i "$DB_POD" -- sh -ec \
    'exec psql -Xq -v ON_ERROR_STOP=on -U "$POSTGRES_USER" -d "$POSTGRES_DB" "$@"' psql "$@"
}
gzip -dc immich.sql.gz | grep -Fx "SELECT pg_catalog.set_config('search_path', '', false);" >/dev/null
gzip -dc immich.sql.gz |
  sed "s/^SELECT pg_catalog\.set_config('search_path', '', false);$/SELECT pg_catalog.set_config('search_path', 'public, pg_catalog', true);/" |
  target_pg --single-transaction
target_pg <<'SQL'
ALTER DATABASE immich SET search_path TO "$user", public, vectors;
ALTER DATABASE immich SET vchordrq.probes TO '1';
SQL
```

On each side, use a fresh DB connection and run the parity checker as the
unprivileged photo reader against the actual frozen mount. Set `$REPO` to the
absolute checkout location, `$PHOTO_ROOT` and `$OTHER_PHOTO_ROOT` to the
absolute mountpoints, and `$REPORT_DIR` to the private directory in the
checker's filesystem. The other mountpoint can be absent when the two checks
run on different hosts; use the actual mountpoint when it is locally visible.
Do not use a bind alias of either photo tree for the working or report directory.

```bash
source_pg() {
  sudo docker exec -i immich-postgres sh -ec \
    'exec psql -Xq -v ON_ERROR_STOP=on -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
}
checker() {
  python3 "$REPO/scripts/immich-photo-parity.py" "$@" --photos "$PHOTO_ROOT" \
    --other-photos "$OTHER_PHOTO_ROOT" --reports "$REPORT_DIR"
}
checker source --check-output
(set -C; source_pg < "$REPO/scripts/immich-db-parity.sql" 2> "$REPORT_DIR/source.psql.log") | checker source
```

For the target, set `$INSPECT_POD` to the isolated inspection pod with photos
at `/photos` and a private 0700 `/tmp/reports` on its `emptyDir`. On the
control host, use the same `checker` function for the local output preflight
with paths in the control host's filesystem. Copy only the code into the pod.

```bash
checker target --check-output
kubectl -n immich exec -i "$INSPECT_POD" -- sh -ec \
  'umask 077; cat > /tmp/checker.py' < "$REPO/scripts/immich-photo-parity.py"
target_checker() {
  kubectl -n immich exec -i "$INSPECT_POD" -- python3 -B /tmp/checker.py target \
    --photos /photos --other-photos /source-photos --reports /tmp/reports "$@"
}
target_checker --check-output
(set -C; target_pg < "$REPO/scripts/immich-db-parity.sql" 2> "$REPORT_DIR/target.psql.log") | target_checker
(set -C; kubectl -n immich exec "$INSPECT_POD" -- cat /tmp/reports/target.report > "$REPORT_DIR/target.report")
```

Retrieve the pod's private `/tmp/reports/target.checker.log` if parity fails.
With the source report transferred securely to the target report directory,
require both pipelines to have succeeded and compare:

```bash
test -s "$REPORT_DIR/source.report" && test -s "$REPORT_DIR/target.report" && \
  cmp -s "$REPORT_DIR/source.report" "$REPORT_DIR/target.report" || exit 1
```

The report compares counts, sequences, extension names, vector indexes and the
source ownership/settings model. It leaves out extension versions, because a
restore installs the image's defaults, and sequence types, because a dump
doesn't keep them for identity columns. Private fingerprints cover application
settings, asset and derived-file metadata, profiles, people and album
membership. The v4.0.1 [asset schema][asset] and [checksum enum][enum] store a
path, algorithm and bytea checksum per original. Only the live baseline's
absolute media paths and full-file SHA-1 are accepted; legacy path hashes and
external roots cannot prove content and stop the gate. Every original and
referenced profile/derived file must be regular and readable with a nonzero
original count; the full tree SHA-256 catches changes outside those references.
Budget time to read both trees. With 36,143 files (106 GiB) the
report took about 17 minutes on docker-host and 18 on the cluster. The dump took
9 seconds and its restore 19.

### Functional rehearsal

Start seeded ML, a fresh Valkey, and finally the API through Git. Use
`kubectl -n immich port-forward --address 127.0.0.1 svc/immich-app 2283:2283`
and an approved existing API key without logging it; without one, authenticated
rehearsal is blocked. The pinned [storage bootstrap][storage] tries to overwrite
markers even with only the API worker. The read-only mount rejects writes; the
bypass also masks missing markers, so check them separately. Check startup,
media reads, map client access, search and OCR. Test writes only with disposable
data or after writer handoff. Set all replicas to zero, verify termination and
discard the Valkey pod/`emptyDir`. Keep the rehearsal DB claim until approved.

## Production PRs and cutover

Review each transition in its own PR; a fresh clone needs no private patches.

1. **Fresh DB claim.** While all controllers are stopped, rename
   `values.persistence.database` to `database-final` in the HelmRelease,
   retaining type, storage class, size, `retain: true` and the DB-only mount at
   `/var/lib/postgresql/data`. Do not set `existingClaim` to the rehearsal
   claim. The pinned chart renders `immich-database-final` instead of
   `immich-database`. Verify the new PVC UID and Bound PV (`.spec.volumeName`)
   differ from the recorded rehearsal pair. The old retained claim is detached,
   not deleted without owner approval. Start DB alone in a subsequent Git
   change. Verify the running DB pod references the new claim and the connected
   database has no application tables (for example `to_regclass('public.asset')`
   is null); do not run Immich migrations before restore.
2. **Writer handoff.** Block clients, drain wait/active/delayed/prioritized/
   paused/waiting-children Valkey work, and stop the Docker server. Look for
   that work under the `immich_bull` key prefix; a search without the prefix can
   look empty while jobs remain. Save the server's
   Compose definition and database volume. Take the final frozen report, dump
   and matched photo snapshot while Docker's DB still runs and the server is
   stopped. Keep the stopped container, its stack and its volumes, because
   rollback needs them. Set the server's restart policy to `no` and turn off the
   stack's automatic updates and webhooks, so nothing can start it again.
   Restore from the verified
   transfer and compare the final pair with the cluster server still at zero.
3. **Production configuration.** Leave `route.yaml` out of the Immich
   Kustomization until step 5. With the server at zero, replace the API ingress
   deny with ingress from `ingress` only; remove the photo mount's `readOnly` and both
   `IMMICH_WORKERS_INCLUDE` and `IMMICH_IGNORE_MOUNT_CHECK_ERRORS`. Permit API
   HTTPS only to `version.immich.cloud` and, while Pocket ID stays on Docker,
   `10.77.20.246/32:443`. For ML HTTPS, restrict to `huggingface.co` and
   `us.aws.cdn.hf.co` with DNS proxying; test an empty cache deliberately on
   disposable state before relying on downloads. Keep all replica counts
   unchanged in this transition. Check that `kubectl -n flux-system get
   kustomization immich` is Ready at the intended `.status.lastAppliedRevision`
   and the HelmRelease is Ready. Check the running DB pod's
   `.spec.volumes[].persistentVolumeClaim.claimName` and the server template's
   writable photo mount and absent rehearsal flags. Start empty Valkey and verified ML, then
   the server, through Git. Valkey is disposable; ask the owner to accept queue
   loss on pod replacement.
4. **Pocket ID access.** Only when testing sign-in, if the issuer is still on
   Docker, give just its Traefik router a dedicated copy of `kds-media-only`
   plus node `10.77.20.20/32`. Do not broaden the shared allowlist. DNS already
   points at Docker LAN; no host alias. Confirm discovery and keys from the
   Immich pod and that other routers still reject the node. After Pocket ID
   moves, a separate PR removes Docker HTTPS egress and allows only the
   `pocket-id` namespace's Pocket ID `app` endpoint on TCP 1411 via the gateway.
   In `no-pods-through-gateways`, preserve the rest of the deny and exempt only
   namespace `immich`, instance `immich`, controller `app`; keep denies for
   other Immich pods. Retire the Docker exception. Keep the HTTPS issuer URL.
5. **Route and DNS.** Over a private path, test fresh sign-in on web and mobile,
   media, a slow upload, WebSockets and jobs. Only then add `route.yaml` to the
   Kustomization. Keep clients blocked until DNS and the real HTTPS paths pass:
   once the route exists, any eligible gateway client can reach it, and a
   tester-only DNS override is **not** access control. Treat all writes as
   production. For LAN DNS,
   leave `immich` in `routeros_docker_app_names` and keep the Docker Compose
   `Host(...)` rule. Add `immich: home_lan` to `routeros_gateway_apps`; as in the
   arrs cutover, derive Docker DNS only for entries not overridden when gateways
   are on. Keep the CI hostname diff unchanged. Assert one DNS record per app,
   Immich to the home gateway while enabled, all other addresses unchanged and
   Immich to Docker with gateways off. Switch public/tailnet DNS separately;
   verify answers, TTLs and client paths before reopening traffic.

## Backups and rollback

The existing 02:00 UTC dump (14 retained) is at 13:00 AEDT. The 01:10 encrypted
sync and 05:00 TrueNAS snapshot can see the **previous** dump. Database-first
ordering is correct, but just before the next successful encrypted sync the
DB recovery point can be about **36 hours old**, plus upload time or failures.
Choose with the owner: recommend moving the existing dump to 12:30 UTC
(23:30 AEDT / 22:30 AEST) to finish before the midnight legacy sync and the
01:10 encrypted sync. Verify timestamps, completion margin and an encrypted
restore. Only a writer freeze gives a deliberately matched dump and photo tree.

To roll back, block clients, set the cluster app and queue to zero in Git and
wait for actual termination. Just before starting Docker's server again, check
that no other pod or job in the namespace could write. If the cluster server
never started, Docker's database and the photos are unchanged, so skip the
restore. Otherwise preserve a separate post-cutover dump and photo
snapshot. Restore the matching pre-cutover photo snapshot and either its DB dump
or the verified preserved Docker database volume. Check parity and verify an
empty queue before reopening Docker; never replay stale jobs. Reverse only
Immich's `home_lan` assignment (keep the shared override logic), reverse its
public/tailnet DNS, and check exact Docker answers after verifying Docker health.
Reverting loses post-freeze uploads, edits, deletions, albums, metadata and
queued work unless separately salvaged. Get owner approval before discarding it.

[restore]: https://github.com/immich-app/immich/blob/v4.0.1/docs/docs/administration/backup-and-restore.md
[storage]: https://github.com/immich-app/immich/blob/v4.0.1/server/src/services/storage.service.ts
[asset]: https://github.com/immich-app/immich/blob/v4.0.1/server/src/schema/tables/asset.table.ts
[enum]: https://github.com/immich-app/immich/blob/v4.0.1/server/src/enum.ts
