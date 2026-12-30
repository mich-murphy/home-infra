# Home monitoring alerts

Grafana is at `https://grafana.local.elmurphy.com` on the `admin` gateway. If the gateway is
down, run `kubectl -n monitoring port-forward svc/metrics-grafana 3000:80`.

Alerts show in Grafana, and nothing sends them to you. Most come from
kube-prometheus-stack and link to the
[upstream runbooks](https://runbooks.prometheus-operator.dev/). The alerts below are the
ones this repo adds, because the stock set doesn't cover them.

If something looks wrong but no alert is firing, check Prometheus Targets. A target that
is missing altogether usually raises no alert; `HomeProxmoxUnreachable` checks for absence.

| Alert | Check and respond |
| --- | --- |
| HomeLVMPoolFilling | Check data and metadata with `lvs` in the OpenEBS node plugin container. Free space inside a volume isn't free space in the pool. Stop new writers and snapshots until there's room. |
| HomeLVMPoolMetricsMissing | Look for a leftover `VolumeSnapshot` first. OpenEBS LVM 1.10.1 [exports no volume metrics][lvm-collector] while any snapshot exists. |
| HomeBackupUnhealthy | Read the `ReplicationSource` conditions, then the mover Job's logs. Fix the cause, run the backup again, and restore from it. A deleted `ReplicationSource` raises no alert. `ResourceExhausted` on a `volsync-*-src` claim, with space free in the pool, means the source volume has never been formatted. Mount it once in a pod, then delete the stuck `volsync-*-src` snapshot and claim and the mover Job. |
| HomeCertificateExpiring | Check the certificate's issuer, order, and challenge. To see what a client receives, run `openssl s_client -connect <address>:443 -servername <name>`. |
| HomeLogLinesLost | The `reason` label says why. Loki's own rate-limit count is left out, because Alloy retries those lines. If the reason is `rate_limited`, the retries ran out. Find the noisy source before raising a limit. |
| HomeProxmoxUnreachable | Check the `proxmox-exporter` target and pod. A missing target, broken route, TLS failure, invalid token, or offline node all trigger this alert. After changing the token in 1Password, refresh the `proxmox-exporter` ExternalSecret and restart the exporter. If the Proxmox CA changes, update the `proxmox-ca` ConfigMap. If the Talos VM is also down, there is no alert. |
| HomeProxmoxStorageFilling | Compare the alert's `storage/<node>/<store>` with the PVE storage summary. Check the backing pool and free up space before the next backup. This checks capacity, not SMART, ZFS health, or availability. |
| HomeProxmoxMemoryHigh | Compare the alert with PVE Summary, `free -h`, and swap use. Check guest allocations and ZFS ARC before growing or starting a guest. This measures reported usage, not memory pressure. |
| HomeProxmoxHardwareMetricsMissing | On Proxmox, check `prometheus-node-exporter.service` and `prometheus-node-exporter-nvme.timer`. The alert also fires if NVMe readings are over 45 minutes old, or if fewer than two drives report. |
| HomeProxmoxPoolUnhealthy | Run `zpool status` on Proxmox. TrueNAS pools aren't covered. |
| HomeProxmoxNVMeUnhealthy | Run `smartctl -H -A` on the drive that the alert names. Check that recent backups restore before you touch the drive. |
| HomeProxmoxTemperatureHigh | Run `sensors` on Proxmox, and check the fans and the load. |

The Proxmox host's own metrics have the label `job="proxmox-hardware"`. To set them up, see
[Hardware metrics](../proxmox-host.md#hardware-metrics). For the health of TrueNAS pools and
drives, use the TrueNAS web page.

These problems raise no alert here:

- **A failed Flux deployment:** run `flux get all -A` after each merge.
- **A dead server:** nothing outside the cluster watches it.
- **Logs written while Alloy restarts:** some can be missed or repeated, because Alloy keeps
  its read positions in temporary storage.

## Tailscale logs

Alloy excludes the `tailscale` containers in `tailnet-router` and
`friends-media`. A harmless router-container test line did not reach Loki;
a control from another pod did. The same rule covers `friends-media`, which
has not run yet. Kubernetes events remain configured for collection from
both namespaces.
Entries from before the exclusion age out under Loki's seven-day retention.

Use `kubectl logs` on the Deployment in the corresponding namespace with
`-c tailscale` in a private terminal. Don't paste login URLs. Direct logs
from replaced pods may be lost.

## Disk speed during a backup

Graph this while a real backup runs. It must stay below 0.010 seconds:

```promql
histogram_quantile(0.99, sum by (le) (rate(etcd_disk_wal_fsync_duration_seconds_bucket[5m])))
```

[lvm-collector]: https://github.com/openebs/lvm-localpv/blob/v1.10.1/pkg/collector/lv_collector.go
