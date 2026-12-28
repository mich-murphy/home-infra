# Immich cutover

Use the [shared Git cutover](kubernetes-migration.md#how-one-app-moves). Stage four controllers at zero with
no route, API worker only and the photo mount read-only. Never delete the
namespace, release or photo claim to stop Immich.

## Prepare and rehearse

- Verify `ExternalSecret/immich` is Ready and the target uses the existing
  database password. Restore app settings from PostgreSQL. Override only the
  ML URL to its Service. Check capacity and measure cold startup before
  increasing DB, API or ML probe budgets.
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

1. **Fresh DB claim.** While all controllers are off, rename
   `values.persistence.database` to `database-final`. Keep the size, class,
   retention and DB-only mount. Check that `immich-database-final` has a new
   PVC UID and Bound PV. Retain the rehearsal claim. Start only DB in Git
   for the restore. Verify the pod uses the new claim and
   `to_regclass('public.asset')` is null. Do not run app migrations yet.
2. **Cold copy.** When activation CI passes, fence clients and drain all
   Valkey work, including paused, delayed and waiting-children jobs. Check
   the `immich_bull` key prefix. Stop and fence the Docker server. Leave its
   DB running for the final report and dump. Capture the matching photo
   snapshot, restore the dump and compare the final pair with the API off.
3. **Activation PR.** Make the photo mount writable. Remove
   `IMMICH_WORKERS_INCLUDE` and `IMMICH_IGNORE_MOUNT_CHECK_ERRORS`. Permit
   ingress from `ingress` only. Permit API HTTPS only to `version.immich.cloud`
   and, while Pocket ID is on Docker, `10.77.20.246/32:443`. Limit ML HTTPS to
   `huggingface.co` and `us.aws.cdn.hf.co` through DNS proxying. Test model
   downloads on disposable data. Enable verified ML, fresh Valkey and API.
   List `route.yaml`. Point the scheduled dump at the new DB as part of
   the backup handoff. Get approval for queue loss on Valkey replacement. Verify the reconciled API mount and flags.
4. **Pocket ID access.** If the issuer is on Docker, give only its Traefik
   router a dedicated copy of `kds-media-only` plus `10.77.20.20/32`. Keep
   the shared allowlist unchanged. Confirm discovery and keys from the API,
   and confirm unrelated routers reject the node. For the cluster issuer,
   follow the [Pocket ID caller steps](pocket-id-cutover.md#fence-docker-bootstrap-and-prepare-callers).
5. **Verify before DNS.** Keep ordinary clients fenced. Test fresh web and
   mobile sign-in, media, a slow upload, WebSockets and jobs. Check the first
   dump and encrypted file backup, then switch the LAN `home_lan` mapping
   and public record. Check both paths before reopening traffic.

## Backups and rollback

The existing 02:00 UTC dump (14 retained) is at 13:00 AEDT. The 01:10 encrypted
sync and 05:00 TrueNAS snapshot can see the **previous** dump. Database-first
ordering is correct, but just before the next successful encrypted sync the
DB recovery point can be about **36 hours old**, plus upload time or failures.
Choose with the owner: recommend moving the existing dump to 12:30 UTC
(23:30 AEDT / 22:30 AEST) to finish before the midnight legacy sync and the
01:10 encrypted sync. Verify timestamps, completion margin and an encrypted
restore. Only a writer freeze gives a deliberately matched dump and photo tree.

Use the shared rollback order. Block clients and verify no cluster pod or
job can write before starting Docker's server. If the API never ran and the
source pair is unchanged, no restore is needed. Otherwise save a separate
post-move dump and photo snapshot, then restore the matching pre-move photos
and DB. Check parity and an empty queue. Do not replay stale jobs. The old
point loses uploads, edits, deletions, albums, metadata and queued work
unless salvaged. Get owner approval before discarding them.

[restore]: https://github.com/immich-app/immich/blob/v4.0.1/docs/docs/administration/backup-and-restore.md
[storage]: https://github.com/immich-app/immich/blob/v4.0.1/server/src/services/storage.service.ts
[asset]: https://github.com/immich-app/immich/blob/v4.0.1/server/src/schema/tables/asset.table.ts
[enum]: https://github.com/immich-app/immich/blob/v4.0.1/server/src/enum.ts
