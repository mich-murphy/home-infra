# Proxmox host policy

<!-- markdownlint-disable MD013 -->

The Proxmox node (mirrored NVMe `rpool`) is not under Ansible. Terraform owns the guests; host-level policy is applied by
hand and recorded here so it can be re-applied after a reinstall.

## Access

- SSH accepts public keys only (`PasswordAuthentication no`).
- `en_AU.UTF-8` is generated so forwarded client locales do not trip Perl
  warnings in the PVE tooling.

## Thermal and fan policy

Two oneshot units in `/etc/systemd/system`, both `WantedBy=multi-user.target`:

| Unit | Script | Purpose |
| --- | --- | --- |
| `supermicro-fan-thresholds.service` | `/usr/local/sbin/set-supermicro-fan-thresholds` | Sets the BMC Lower Critical threshold to 140 RPM on `CPU_FAN1/2` and `SYS_FAN1/2` so the low-RPM Noctua fans do not raise SEL alarms. Only `lcr` is settable on this BMC, so the script sets that field alone and retries while the BMC finishes booting. |
| `cpu-thermal-policy.service` | `/usr/local/sbin/set-cpu-thermal-policy` | Keeps RAPL PL1 at 65 W and caps PL2 at 125 W (stock 219 W) so turbo bursts no longer reach 100 °C, and sets the BMC fan mode to Standard (`ipmitool raw 0x30 0x45 0x01 0x00`) instead of Optimal. |

Check state with `systemctl --failed`, `ipmitool sdr type fan`, `ipmitool sel elist | tail`,
and `cat /sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw`.

## Guest memory budget

| Guest | RAM | Notes |
| --- | --- | --- |
| truenas (101) | 10 GiB | ZFS ARC inside the guest; keep as is. |
| docker-host (102) | 10 GiB | Raised from 8 GiB; balloon pinned at max. |
| unifi-controller (111) | 3 GiB | Stopped by policy on the 32 GiB board. |
| host ZFS ARC | 3 GiB max | `zfs_arc_max` in `/etc/modprobe.d/zfs.conf`. |

With UniFi stopped, running guests total 20 GiB. Adding the 3 GiB
host ARC ceiling leaves 9 GiB nominally, before other host/QEMU overhead,
hardware-reserved memory and safety margin. Starting UniFi at its maximum
reduces that remainder to 6 GiB. Check measured available memory before growing
a guest or starting UniFi; do not start VM 111 during the nightly vzdump window.

## Swap

The host has no disk swap. Guests are fixed-RAM with ballooning pinned or
disabled, so under memory pressure the kernel previously had nothing to reclaim
short of killing a kvm process. `zram-tools` provides a single ~4 GiB lz4 zram
device at priority 100 as OOM insurance: `/etc/default/zramswap` sets
`CORES=1`, `PERCENT=12`, `PRIORITY=100`, `ALGO=lz4`, and `zramswap.service` is
enabled. Do not add a disk-backed swapfile on `rpool` — ZFS-backed swap can
deadlock under memory pressure.

## Backups

Daily vzdump to TrueNAS.

| Item | Value |
| --- | --- |
| PVE storage | `truenas-backups`, NFSv4.2, the TrueNAS `slow/backups/proxmox` export, content `backup` |
| Job | `backup-truenas-daily`, 02:30, all guests except Ubuntu templates 9001 and 9003, snapshot mode, zstd, `repeat-missed` |
| Retention | `keep-daily=7,keep-weekly=4,keep-monthly=3` on both job and storage |
| TrueNAS side | dataset, export and snapshot task recorded in [truenas-storage.md](truenas-storage.md) |

Each run is a full image. The refquota bounds live referenced backup data,
not the dataset's retained snapshots; budget both when assessing pool usage.
It does not by itself cap the total retention footprint. TrueNAS VM 101 is included deliberately: its boot disk lives
on `rpool`, so a copy on the data pool is the only way to rebuild it without
reinstalling.

The hypervisor's management address is on MGMT and TrueNAS is a VM on SRV.
Backup NFS used to be routed through the RB5009 and back down the same 1 Gbps
`eno2` link (about 50 MB/s writes). Since 2026-12-01 the host mounts the export
from its own SRV address, `network.infrastructure.proxmox_nfs` (10.77.20.10),
so the traffic stays inside the box (about 118 MB/s writes, 1.6 GB/s reads)
and the router no longer has a Proxmox -> TrueNAS rule.

This host config is not managed by Ansible; it lives in two files:

- `/etc/network/interfaces` declares `vmbr0v20` (bridge-ports `eno2.20`, the
  bridge qemu-server otherwise auto-creates for VLAN 20 guests) with
  `address 10.77.20.10/32`. The /32 gives no subnet route: a `post-up` adds a
  single host route to TrueNAS (10.77.20.101), so every other SRV address is
  still reached via the router from 10.77.1.100.
- `/etc/network/srv-nfs.nft` (loaded by a second `post-up`) is the
  `inet srv_nfs` table. It allows only NFS (tcp 2049), rpcbind (tcp/udp 111)
  and ICMP echo out of `vmbr0v20` to TrueNAS plus their replies, and drops
  anything else in or out of that bridge and to 10.77.20.10.

A backup of the previous file is `/etc/network/interfaces.bak-2026-12-01`.
Don't `ifreload -a` casually: check with `ifreload -a -s` and
`ifquery --check vmbr0v20` first, and confirm `tap102i0` and `fwpr101p0` are
still on `vmbr0v20` afterwards. The TrueNAS `backups/proxmox` export allows
only 10.77.20.10.

The RouterOS role supports overriding the API host and port for the case where
it is run from outside MGMT.

## Known gaps

- PVE's own notification target remains disabled, so native backup/job alert
  delivery still needs configuration. Beszel now has CPU, memory, disk and
  status alerts for Proxmox and Docker, and its SMTP test was accepted on
  2026-10-07, with inbox receipt subsequently confirmed by the user. See
  [monitoring configuration](docker-deployment.md#monitoring-configuration).
  Resource/pool monitoring does not replace native backup and TrueNAS alerts.
- The TrueNAS guest runs without the QEMU guest agent by design.
- The UniFi controller guest is intentionally stopped and not started on boot.
