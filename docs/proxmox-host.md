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

## Hardware metrics

Debian's node exporter gives Prometheus the host's temperatures, disk activity, ZFS pool
state, and NVMe health. The package starts on every address as soon as it's installed, so
limit it first:

1. Create `/etc/systemd/system/prometheus-node-exporter.service.d/override.conf`:

   ```ini
   [Unit]
   Wants=network-online.target
   After=network-online.target

   [Service]
   ExecStart=
   ExecStart=/usr/bin/prometheus-node-exporter --web.listen-address=10.77.1.100:9100 --collector.disable-defaults --collector.hwmon --collector.zfs --collector.diskstats --collector.netdev --collector.meminfo --collector.loadavg --collector.textfile --collector.textfile.directory=/var/lib/prometheus/node-exporter
   IPAddressDeny=any
   IPAddressAllow=10.77.20.20
   ```

1. Mask the timers that aren't needed, and then install the packages:

   ```sh
   systemctl daemon-reload
   systemctl mask prometheus-node-exporter-{apt,ipmitool-sensor,mellanox-hca-temp,smartmon}.timer
   apt-get install --no-install-recommends \
     prometheus-node-exporter prometheus-node-exporter-collectors nvme-cli
   ```

1. Check that `ss -ltn 'sport = :9100'` lists only `10.77.1.100`, and that
   `systemctl list-timers 'prometheus-*'` lists only the NVMe timer.

Only the Talos node can read the metrics. Requests from the host itself are refused too.

## Memory

The following table shows how the server's memory is divided:

| Guest | RAM |
| --- | --- |
| truenas (101) | 8 GiB |
| docker-host (102) | 3 GiB |
| talos-home (103) | 11 GiB |
| unifi-controller (111) | 3 GiB, stopped by default |
| Host ZFS ARC | 3 GiB maximum, `zfs_arc_max` in `/etc/modprobe.d/zfs.conf` |

Before you grow a guest or start VM 111, check the host's available memory.
Don't start VM 111 during the nightly backup.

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
| Excluded | Templates 9001 and 9003 |
| Retention | `keep-daily=7,keep-weekly=4,keep-monthly=3` |

The job includes TrueNAS on purpose: its boot disk is on `rpool`.

PVE notifications are off, so backup failures don't send alerts.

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
