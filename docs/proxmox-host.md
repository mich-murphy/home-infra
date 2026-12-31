# Proxmox host

No infrastructure code manages the Proxmox host. Apply these settings by hand,
and reapply them after a reinstall. Terraform owns the guests.

## Access

- SSH accepts public keys only.
- Terraform provisions the guests through its own dedicated account. The
  credentials are in 1Password.
- Generate the `en_AU.UTF-8` locale so that PVE tools don't print Perl locale
  warnings.

## Fan and power policy

Two oneshot units in `/etc/systemd/system` run at boot:

| Unit | Effect |
| --- | --- |
| `supermicro-fan-thresholds.service` | Sets the BMC lower critical threshold to 140 RPM on `CPU_FAN1/2` and `SYS_FAN1/2` |
| `cpu-thermal-policy.service` | Sets RAPL PL1 to 65 W and PL2 to 125 W, and sets the BMC fan mode to Standard |

To check them, run `systemctl --failed`, `ipmitool sdr type fan`, and
`ipmitool sel elist | tail`.

## Memory

The following table shows how the server's memory is divided:

| Guest | RAM |
| --- | --- |
| truenas (101) | 8 GiB |
| docker-host (102) | 3 GiB, stopped |
| talos-home (103) | 13 GiB |
| unifi-controller (111) | 3 GiB, stopped by default |
| Host ZFS ARC | 3 GiB maximum, `zfs_arc_max` in `/etc/modprobe.d/zfs.conf` |

Before you grow a guest or start VM 111, check the host's available memory.
Don't start VM 111 during the nightly backup. VM 102 no longer fits at 3 GiB, so set it to
1 GiB before you start it.

The host has no disk swap. `zram-tools` provides about 4 GiB of zram swap:
`/etc/default/zramswap` sets `CORES=1`, `PERCENT=12`, `PRIORITY=100`, and
`ALGO=lz4`. Don't add a swap file on `rpool`, because ZFS-backed swap can
deadlock.

## Backups

The following table describes the backup job:

| Item | Value |
| --- | --- |
| Storage | `truenas-backups`, NFSv4.2 to `slow/backups/proxmox` |
| Job | `backup-truenas-daily` at 02:30, snapshot mode, zstd, `repeat-missed` |
| Excluded | Templates 9001 and 9003, and the app disk of VM 103 |
| Retention | `keep-daily=7,keep-weekly=4,keep-monthly=3` |

The job includes TrueNAS on purpose: its boot disk is on `rpool`.

PVE notifications are off. [Grafana](runbooks/monitoring.md) raises an alert if the nightly backup
fails or is missed.

### Backup network

The host reaches TrueNAS from its own SRV address, `10.77.20.10`, so backup
traffic doesn't cross the router. Two files set this up:

- `/etc/network/interfaces` defines `vmbr0v20` on `eno2.20` with
  `10.77.20.10/32` and a host route to `10.77.20.101`.
- `/etc/network/srv-nfs.nft` loads the `inet srv_nfs` table. It allows only
  NFS (TCP 2049), rpcbind (TCP and UDP 111), and ICMP echo to TrueNAS.

Before you run `ifreload -a`, preview it with `ifreload -a -s` and
`ifquery --check vmbr0v20`. Afterward, confirm that `tap102i0` and `fwpr101p0`
are still on `vmbr0v20`.
