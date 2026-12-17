# TrueNAS storage

No infrastructure code manages TrueNAS. Make changes in the TrueNAS UI or API,
then update this page. It records the intended storage configuration for
TrueNAS 25.10.9 (Goldeye).

## Pool

| Item | Value |
| --- | --- |
| Pool | `slow` |
| Data vdev | Mirror, 2 × 10 TB HDD |
| Special vdev | Mirror, 2 × 960 GB Kingston DC600M SSD with power-loss protection |
| Scrub schedule | Sunday 01:00, 28-day threshold |
| SMART short tests | Saturday 01:00, weekly |
| SMART long tests | 06:00 on days 2 and 9 for HDDs; days 16 and 23 for SSDs |

TrueNAS 25.10 [migrated scheduled SMART tests to cron](https://www.truenas.com/docs/scale/25.10/gettingstarted/versionnotes/).
All five jobs were enabled after the upgrade.

The special vdev is pool-critical. If you lose both SSDs, you lose the pool.
Follow these rules:

- Identify a drive by serial number or WWN, not by its `/dev/sdX` letter.
  Letters can change after a reboot.
- Don't hot-unplug a special-vdev SSD.
- Keep `special_small_blocks` below the dataset's `recordsize`. If they're
  equal, every block goes to the SSDs and fills them.
- `special_small_blocks` is 64K except on `slow/photos`, where it is 512K.
  Changing the threshold does not move existing blocks.

## Datasets

| Dataset | `recordsize` | `sync` | Notes |
| --- | --- | --- | --- |
| `slow/media` | 1M | `disabled` | `refquota` 7T |
| `slow/media/music` | 1M | `standard` | Local override |
| `slow/media/audiobooks` | 1M | `standard` | Local override |
| `slow/photos` | 1M | `standard` | `refquota` 512G, Immich |
| `slow/owncloud` | 128K | `standard` | Nextcloud data, case-insensitive, NFSv4 ACLs |
| `slow/backups` | 1M | `standard` | Parent of `proxmox` |
| `slow/backups/proxmox` | 1M | `standard` | `refquota` 1.5T, Proxmox backup target |

All datasets use LZ4 and `atime=off`. All except `slow/owncloud` use POSIX
ACLs. Keep `sync=standard` on `photos`, `owncloud` and the Proxmox backup
export. Set it explicitly on music and audiobooks: inheriting from `slow/media`
would ignore requests for durable writes. You can verify both the value and
its source with `zfs get sync slow/media slow/media/music slow/media/audiobooks`.

`refquota` limits live data only, not snapshots. The total size of
`slow/backups/proxmox` can exceed 1.5T. Don't shorten retention to fix this.

## Shares

- NFS is v4 only, with `allow_nonroot=true` and two server threads.
- Every export uses `sec=sys,rw,root_squash,all_squash` and has an empty
  `networks` field.

| Export | Allowed host | Mapped UID/GID |
| --- | --- | --- |
| `media`, `media/music`, `media/audiobooks` | `10.77.20.246` (docker-host) | 1215 |
| `photos` | `10.77.20.246` | 1210 |
| `owncloud` | `10.77.20.246` | 1205 (`nextcloud` user) |
| `backups/proxmox` | `10.77.20.10` (Proxmox SRV address) | 1225 |

The SMB share on `slow/owncloud` is off. Keep it off: direct SMB
writes bypass Nextcloud's file cache.

## Protection

- Daily ZFS snapshots of `photos`, `owncloud`, `media/music`, and
  `media/audiobooks`, kept for 7 days.
- Daily recursive snapshots of `slow/backups` at 06:00, kept for 14 days.
- Daily cloud sync to Backblaze B2 at 00:00 for `photos`, `owncloud`, and
  `music`. Backblaze [server-side encryption](https://www.backblaze.com/docs/cloud-storage-server-side-encryption)
  protects data at rest. TrueNAS client-side encryption is off. The photos
  task includes `photos/backups`, so Immich dumps need separate encryption
  before upload if the provider must not be able to read them.
- Native email alerts use SMTP on port 587 with STARTTLS, at the WARNING
  level.

On 2026-12-17, all three B2 sync tasks reported `403` (cap exceeded) before
the upgrade. The alerts remained after reboot. Check for successful syncs
before relying on these offsite copies.

No replication task exists, and nobody has tested a restore from B2.

## Open fault

In October 2026, the SSD with serial `50026B7687168A10` on HBA PHY 3 logged
SATA link errors. A guarded scrub stopped when the error counters increased.
After the cable was replaced, scrub job 142 started on 2026-10-09. Its result
is unknown. The 2026-12-06 scrub finished with zero errors. PHY 3 counters
were zero on 2026-12-17, but all observations were after the NAS reboot.

Before you close the fault, check `sudo zpool status -LPv slow`. Confirm that
the last scrub finished with no errors. Then confirm that the PHY 3 counters
haven't increased. A cancelled scrub can report `SUCCESS` in the API, so don't
use the job status alone.
