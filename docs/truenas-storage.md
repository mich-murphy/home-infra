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
| `slow/nextcloud` | 128K | `standard` | `refquota` 512G, Nextcloud data, case-insensitive, NFSv4 ACLs |
| `slow/backups` | 1M | `standard` | Parent of `proxmox` |
| `slow/backups/proxmox` | 1M | `standard` | `refquota` 1.5T, Proxmox backup target |

All datasets use LZ4 and `atime=off`. All except `slow/nextcloud` use POSIX
ACLs. Keep `sync=standard` on `photos`, `nextcloud` and the Proxmox backup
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
| `media`, `media/music`, `media/audiobooks` | `10.77.20.246` (docker-host, switched off) and `10.77.20.20` (Kubernetes node) | 1215 |
| `photos` | `10.77.20.246` and `10.77.20.20` | 1210 |
| `nextcloud` | `10.77.20.246` and `10.77.20.20` | 1205 (`nextcloud` user) |
| `backups/proxmox` | `10.77.20.10` (Proxmox SRV address) | 1225 |

The SMB share on `slow/nextcloud` is off. Keep it off: direct SMB
writes bypass Nextcloud's file cache.

## Protection

- Daily ZFS snapshots of `photos`, `nextcloud`, `media/music`, and
  `media/audiobooks`, kept for 7 days.
- Daily recursive snapshots of `slow/backups` at 06:00, kept for 14 days.
- Daily encrypted cloud sync to a Backblaze B2 bucket, listed in the following table.
  TrueNAS encrypts the files before upload, so Backblaze can see their names but not
  their contents. The B2 key can't permanently delete files, and the bucket keeps
  replaced and deleted files for 30 days, or 14 days for VM backups. The key,
  password, and salt are in the 1Password item `backblaze-home-files`.
- Native email alerts use SMTP on port 587 with STARTTLS, at the WARNING
  level.

| Cloud sync | Starts | Uploads |
| --- | --- | --- |
| `nextcloud` | 01:00 | Everything |
| `photos` | 01:10 | Everything, including Immich's database dumps, except its thumbnails and converted videos |
| `media/audiobooks` | 01:20 | Everything |
| `media/music` | 01:30 | Everything |
| `backups/proxmox/dump` | 03:00 | VM backups made on days 1, 8, 15, 22, and 29, except docker-host's (VM 102) and UniFi's (VM 111) |

No replication task exists, so B2 holds the only copies outside this pool. These
have no copy there:

- The rest of `slow/media`, which has no scheduled snapshots either.
- The docker-host and UniFi VM backups.
- Immich's thumbnails and converted videos. Immich can recreate them after a restore.

### Backblaze caps

Backblaze refuses requests with a `403` once a cap is reached. Storage has one cap, and
daily downloads and Class B transactions have their own. The daily ones
[reset at midnight GMT](https://www.backblaze.com/docs/cloud-storage-data-caps-and-alerts).
Before a large restore, raise both daily caps on the Caps & Alerts page.

- The storage cap was stopping uploads on 2026-12-17, and still was at midnight on
  2026-12-25. They succeeded once the cap was raised that day.
- On 2026-12-25, the download cap stopped a backup test shortly after a 1.7 GB restore.
  Restic has to read from B2 to make a backup, so this cap can stop backups too.

### Restore tests

| Date | Data | Result |
| --- | --- | --- |
| 2026-12-25 | Encrypted `nextcloud` | Restored to a laptop with rclone, using only the 1Password item. All 1,138 files matched the live copy by SHA-256. File permissions weren't checked. |
| 2026-12-25 | One folder of encrypted `nextcloud` | Restored with the commands in the [recovery kit](runbooks/recovery-kit.md). All 49 files matched the live copy by SHA-256. |
| 2026-12-27 | Immich's scheduled database dump, from the TrueNAS copy | Restored to a throwaway PostgreSQL on the cluster. All 359,916 rows in 88 tables matched the dump. The photos weren't part of this test. |
| 2026-12-27 | Immich's 26 December database dump, from Backblaze | Downloaded and decrypted with rclone. It matched the TrueNAS file by SHA-256. It wasn't loaded into a database. |
| 2027-01-01 | Encrypted `nextcloud` | Downloaded and decrypted with rclone. All 1,142 files matched the live copy by SHA-256. File permissions weren't checked. |
| 2027-01-01 | Encrypted `photos`, `media/music`, and `media/audiobooks` | Compared with TrueNAS using `rclone cryptcheck`, which checks contents without a full download. All 36,234, 12,761, and 893 files matched. This wasn't a restore. |
| 2027-01-01 | That day's backups of the TrueNAS, Kubernetes, and UniFi VMs, from Backblaze | Downloaded and decrypted with rclone. All three matched the originals by SHA-256, and the originals passed `vma verify`. No VM was built from them. |
| 2027-01-01 | Immich's 31 December database dump, from the TrueNAS copy | Loaded into a throwaway PostgreSQL on the cluster without errors. It had the same 88 tables as the live database. Immich wasn't run on it. |

## Resolved: SSD link errors on PHY 3

The cable for SSD `50026B7687168A10` was replaced after SATA link errors
in October 2026. On 2026-12-18, `zpool status -LPv slow` showed both SSDs
online, no device errors and a completed 2026-12-06 scrub with zero errors.
All four PHY 3 error counters stayed at zero from 17 to 18 December across
the overnight backup window, with no intervening reboot.

If errors recur, check the PHY counters and the scrub result in `zpool status`.
A cancelled scrub can report `SUCCESS` in the API.
