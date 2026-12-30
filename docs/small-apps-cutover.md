# Small app rollback and restore

For Miniflux, Audiobookshelf, CouchDB and Pinchflat, use the
[shared rollback order](kubernetes-migration.md#how-one-app-moves). Keep
Docker's original containers and data. Do not merge divergent database files.

## Restore and check the data offline

Restore to separate claims using the [VolSync restore example](media-cutover.md#prove-the-real-state-backups)
and each app's `backup.yaml`. Match the restore capacity and mover security
settings to the source. Check space and [Backblaze caps](truenas-storage.md#backblaze-caps)
first. To prove an exact backup, compare the Restic snapshot ID saved by the
source with the ID read by the restore mover. `restoreAsOf` alone does not
prove that the intended backup was restored. If the daily cap blocks a
restore, verify a local `app-lvm` snapshot restore for recovery if the pool
survives. It is not off-site proof. Keep the Docker copy and retry off-site
after the cap resets.

| App | Docker named volume | Cluster claim | Path in claim | Data owner |
| --- | --- | --- | --- | --- |
| Miniflux | Use the original PostgreSQL dump or retained DB volume | `miniflux` | PostgreSQL data and WAL | `999:999` |
| Audiobookshelf | `audiobookshelf-data` | `audiobookshelf-config` | `.` | Group `1215`, set by `fsGroup` |
| Audiobookshelf | `audiobookshelf-metadata` | `audiobookshelf-metadata` | `.` | Group `1215`, set by `fsGroup` |
| CouchDB | `couchdb-data` | `couchdb` | `data` | `5984:5984` |
| Pinchflat | `pinchflat-data` | `pinchflat` | `.` | `1215:1215` |

Compare file counts and hashes, paths, types, modes and symlink targets.
Check ownership and write access as the app UID, including each DB parent.
Keep SQLite databases and their journals together and require
`PRAGMA integrity_check;` to return `ok` on a private copy. Never chown NFS.
For a cold rescue, save the cluster data separately after the writer stops;
use both Audiobookshelf claims from the same stop. Never overwrite the
original Docker dump with a cluster rescue. A new handoff needs fresh copies
and proof, not the previous window's results.

## App checks and rollback risks

### Miniflux

Start `miniflux-db` before the Docker app and wait for it to be healthy. For a
logical restore, compare row counts and content hashes, sequence values and
`is_called`, indexes, constraints, extensions, collation and encoding. On a
separate restored claim, start PostgreSQL without a network listener and run
`pg_amcheck`. Check browser sign-in, a feed refresh and a Google Reader
client read-state change. Rollback loses cluster entries, read/star state
and settings.

### Audiobookshelf

The app and its backups run as 1215. To go back to root on the cluster, set
`fsGroup: 0` as well as the root user. Without it, root can't write to files
that 1215 created.

The two local claims do not include `/data/audiobooks`. Restore a sample from
[encrypted Backblaze storage](runbooks/recovery-kit.md#restore-files-from-backblaze)
and compare its hash. Check permissions separately; restoring bytes does not
restore permissions. Verify the NAS export and write access, then play, seek
and reconnect to check saved progress. Rollback loses progress and library
or settings changes. Reconcile NAS changes separately.

### CouchDB

Keep the original Docker container: its writable layer holds the UUID.
Compare UUIDs privately, restore the whole data tree, and compare database
and document counts and checkpoints. Test an Obsidian change in both
directions. Check CORS preflights from `app://obsidian.md`,
`capacitor://localhost` and `http://localhost` (204, requested allowed
headers and `Vary: Origin`); an unknown origin must not get an allowance.
Pause sync before rollback. New documents, revisions and checkpoints are lost.

### Pinchflat

VolSync covers `/config`, not the `media/youtube` NAS subtree. Before
starting restored state with `/downloads` writable, snapshot the NAS
dataset and verify selective recovery. Disable **Download Media** and
manual triggers. That does not fence queued jobs. On a private cold SQLite
copy, require this count to be zero:

```sql
SELECT count(*) FROM oban_jobs
WHERE state IN ('executing','available','scheduled','retryable')
  AND (worker LIKE '%MediaRetentionWorker'
    OR worker LIKE '%MediaQualityUpgradeWorker'
    OR worker LIKE '%MediaDownloadWorker'
    OR worker LIKE '%DeletionWorker'
    OR worker LIKE '%FileSyncingWorker');
```

Stay outside the 01:00 and 02:00 UTC retention and quality-upgrade windows.
Verify the mount subtree and test file creation, rename and removal as UID
1215. Before resuming normal jobs, verify one controlled download plays and
has the right owner. Rollback loses job/history changes and can leave new,
missing or overwritten NAS files. Recover selectively, not by reverting the
whole dataset.
