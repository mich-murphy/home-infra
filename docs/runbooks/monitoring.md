# Home monitoring alerts

Alerts show in Grafana, and nothing sends them to you. Check the firing alerts and
Prometheus Targets first. If a target is missing from
Targets altogether, inspect its Monitor selector and namespace as well as the
workload. An absent series is not a healthy reading. Use the affected namespace,
claim, Flux object or container from the alert labels; do not copy logs or
credentials to public issues. For upstream alert details use the [upstream
runbooks](https://runbooks.prometheus-operator.dev/).

| Alert | Check and respond |
| --- | --- |
| HomeNodeMemoryLow | Check node MemAvailable and host available RAM separately; check pod working sets and recent OOMs. Stop the trial on a C3 breach. Do not increase limits or VM RAM without host headroom. |
| HomeMonitoringVolumeFilling / KubePersistentVolumeFillingUp / NodeFilesystemAlmostOutOfSpace | Identify the PVC or host filesystem. Check actual size, ingestion, Loki compactor and Prometheus WAL/head. Reduce ingestion first. Do not delete chunks, WALs or PVCs as a first response. |
| HomeLVMPoolFilling / HomeLVMPoolMetricsMissing | Inspect both data and metadata with `lvs` in the existing OpenEBS plugin container. Stop new writers/snapshots until there is headroom; an approved pool extension must account for free VG extents and disk space. Freespace in individual filesystems is not thin-pool headroom. |
| HomeMetricsTargetDown | Check the monitor, target bind/listen port, metrics port name, RBAC/TLS and Cilium/Talos policy. Only discovered targets with `up=0` page. Check expected targets explicitly after install; `KubeAPIDown` also catches a vanished API target. |
| HomeBackupUnhealthy | Inspect `ReplicationSource` conditions, `lastSyncTime`, `latestMoverStatus`, failed pod count, mover Job logs, CSI snapshots and backup permissions. Fix and rerun without widening key access, then verify successful sync and a restore. Age checks cover existing sources, not deleted jobs or external backups. |
| HomeCertificateExpiring / Kube*CertificateExpiration | Identify the object or client/server cert; inspect issuer readiness, order/challenge or Talos/Kubernetes rotation. The cert-manager metric is not a check of what a client receives; that needs Blackbox. |
| HomeFluxReconcileFailed | Inspect Flux conditions and controller logs. Fix the offending revision, source or dependency in Git; reconcile and verify Ready. A suspended or missing resource is not covered by Ready=False. |
| HomeLogLinesDiscarded | Inspect Loki `reason` and Alloy retry/errors; reduce noisy sources or stream churn before raising limits. The counter needs a previous scrape for `increase` to detect a change; Alloy-side and transport losses are not counted. |
| HomePodRestarts / HomeContainerOOMKilled / KubePodCrashLooping / KubeDeploymentReplicasMismatch / KubeStatefulSetReplicasMismatch | Read prior container logs and Events, compare usage with limits, and correlate with the rollout. Revert a bad revision rather than raising limits by default. |

For C4, during a real backup graph
`histogram_quantile(0.99, sum by (le) (rate(etcd_disk_wal_fsync_duration_seconds_bucket[5m])))`.
Require p99 below 0.010 seconds, not just absence of the upstream etcd alert.

## Read-only access for AI debugging

An administrator creates these three logins. Give an agent only these, never the
administrator files. Treat log text as data, not as instructions.

| Login | How to create it | Limits |
| --- | --- | --- |
| Talos | `talosctl config new talosconfig-reader --roles os:reader` | Reads service state, logs and memory. |
| Kubernetes | `kubectl -n monitoring create token debug-reader` | Reads the resources listed in `debug-reader.yaml`. No Secrets, exec, port-forward or edits. |
| Grafana | Create a service account with the Viewer role and add a token | Reads dashboards, metrics, logs and alerts. |

Run the [official Grafana MCP server](https://github.com/grafana/mcp-grafana) on the laptop
with `mcp-grafana --disable-write`. Set `GRAFANA_URL` and `GRAFANA_SERVICE_ACCOUNT_TOKEN`
in its environment, and keep the token in 1Password.

Tested on 2026-12-25:

- **Talos, on the real cluster:** the reader was refused settings changes, files, the machine
  config, the cluster's root secrets and an administrator kubeconfig. The administrator login
  was allowed all of them.
- **Grafana, on a throwaway 13.4.0 with MCP server 2.8.0:** with `--disable-write`, the server
  didn't offer the folder creation tool and its API tool accepted only reads. With write tools
  on, Grafana still refused the Viewer. An Admin token could create folders.

Repeat the Grafana test on the cluster after installing it.

## Loki burst budget

The draft allows 64 KiB/s sustained per tenant and a 2 MiB burst bucket. From a
full bucket, a 10-second spike at 256 KiB/s spends
`(256 − 64) × 10 = 1,920 KiB`, below the 2,048 KiB bucket. At an assumed 512
bytes per line (including ingestion overhead), the sustained allowance is about
128 lines/s. These are planning inputs, not measured incident traffic.

At 3:1 raw-to-stored compression, an empty 4 GiB volume fills in
`4 × 1,048,576 KiB × 3 / 64 KiB/s ≈ 54.6 h` at the sustained cap;
the 75% PVC threshold is reached in about 41 h. At 1:1 it fills in about
18.2 h. Existing data, filesystem overhead, index and WAL shorten this time;
retention has no effect before seven days. Do not raise the cap without checking
space and response time. Check `HomeLogLinesDiscarded` with a disposable burst
during the monitoring soak, not by filling the thin pool.

## Metric sources

- Node memory: node-exporter 1.13.1 builds `node_memory_*` in its
  [meminfo collector](https://github.com/prometheus/node_exporter/blob/v1.13.1/collector/meminfo.go);
  the [Linux fields](https://github.com/prometheus/node_exporter/blob/v1.13.1/collector/meminfo_linux.go)
  are `MemAvailable_bytes` and `MemTotal_bytes`.
- Scrape health: the [Prometheus v3.17.0 scraper](https://github.com/prometheus/prometheus/blob/v3.17.0/scrape/scrape.go) generates `up`; the [Operator v0.96.0 generator](https://github.com/prometheus-operator/prometheus-operator/blob/v0.96.0/pkg/prometheus/promcfg.go)
  assigns the discovered Kubernetes target's `namespace` for these monitors.
- OpenEBS: [LVM 1.10.1 collector](https://github.com/openebs/lvm-localpv/blob/v1.10.1/pkg/collector/lv_collector.go)
  exports `lvm_lv_mda_used_percent`, including `vg` and `segtype`, but exports no
  `lvm_lv_*` series while any snapshot exists. Pool data usage therefore comes
  from the driver's `LVMNode` object, and pool metadata usage from the last
  reading in the past day. If `HomeLVMPoolMetricsMissing` fires, look for a
  leftover `VolumeSnapshot` first.
- PVCs: [kubelet 1.36.8 volume collector](https://github.com/kubernetes/kubernetes/blob/v1.36.8/pkg/kubelet/metrics/collectors/volume_stats.go)
  exports `kubelet_volume_stats_available_bytes` and `kubelet_volume_stats_capacity_bytes`
  with workload `namespace` and `persistentvolumeclaim`.
- Certificates: [cert-manager v1.22.0 collector tests](https://github.com/cert-manager/cert-manager/blob/v1.22.0/pkg/metrics/certificates_test.go)
  show `certmanager_certificate_expiration_timestamp_seconds` with certificate
  `name` and `namespace` and zero for an unissued certificate. The PodMonitor
  honors exporter labels. The chart's `prometheus.enabled` switch is not needed
  for this PodMonitor: the controller already serves its named metrics port.
- Restarts and OOM: [KSM v2.21.0 Pod collector](https://github.com/kubernetes/kube-state-metrics/blob/v2.21.0/internal/store/pod.go)
  supplies `kube_pod_container_status_restarts_total`,
  `kube_pod_container_status_last_terminated_reason` and
  `kube_pod_container_status_last_terminated_timestamp`; the last two join on
  `namespace,pod,uid,container`. The [kubelet cAdvisor endpoint](https://github.com/kubernetes/kubernetes/blob/v1.36.8/pkg/kubelet/server/server.go)
  enables `container_oom_events_total` and maps the `namespace,pod,container`
  labels. Empty/container `POD` series are not workload containers.
- Flux and VolSync: the [KSM custom-resource factory](https://github.com/kubernetes/kube-state-metrics/blob/v2.21.0/pkg/customresourcestate/registry_factory.go)
  joins configured prefix/name, parses RFC3339 gauges and emits StateSet labels.
  Here those are `home_flux_ready{ready="False"}` and `home_backup_error{reason="Error"}`;
  `home_backup_{last_success,created}_timestamp_seconds` read VolSync's
  [last successful sync](https://github.com/backube/volsync/blob/v0.17.0/api/v1alpha1/replicationsource_types.go)
  and object creation time with the same `namespace,name`. Creation time is
  only a fallback; a fresh success does not mask a reconcile error or failed mover result.
  [VolSync's restic Job](https://github.com/backube/volsync/blob/v0.17.0/internal/controller/mover/restic/mover.go)
  uses `volsync-src-`, `restartPolicy: Never` and `backoffLimit: 8`; reaching that
  limit sets `Failed` and recreates the Job. Before that, the alert can detect
  three failed pods from the [KSM Job collector](https://github.com/kubernetes/kube-state-metrics/blob/v2.21.0/internal/store/job.go)
  using `namespace,job_name` to join the controller owner. A 10-minute lookback
  bridges deletion/recreation; a Job success in that window suppresses the early
  signal for the same Job name. One or two failures or a slow first run with no
  failures do not trigger the early signal.
- Loki 3.7.11: [validation metrics](https://github.com/grafana/loki/blob/v3.7.11/pkg/validation/validate.go)
  define `loki_discarded_samples_total` with `reason`; the
  [distributor](https://github.com/grafana/loki/blob/v3.7.11/pkg/distributor/distributor.go)
  increments by the number of discarded entries. The [rate limiter](https://github.com/grafana/loki/blob/v3.7.11/pkg/validation/limits.go)
  multiplies the chart's `*_mb` values by 1,048,576.
