# Move Jellyfin to Talos

**The owner has not approved moving the GPU. Merging this plan authorises no operational changes.** Keep Docker Jellyfin on Quick Sync (QSV) unless the owner explicitly approves the selected move. Either move removes one blocker to retiring docker-host; leaving Jellyfin there prevents retirement. The GPU path needs explicit approval for the PCI reassignment **and** the outages: the sole cluster node goes down for the image upgrade and again for handover, and handover stops every remaining Docker service. A failed reset can leave Docker without QSV even after rollback and may need a separately approved host power cycle. A proven CPU-only move avoids those VM outages and leaves the GPU with Docker.

## Choose a path

- **CPU only:** run a disposable software FFmpeg benchmark first, then a representative Jellyfin playback rehearsal if it passes. Of 500 recorded plays, 282 encoded video; concurrency is unknown. Measure sustained real-time speed and memory for 1080p H.264, 4K 10-bit HEVC with HDR tone mapping, and subtitle burn-in. Agree peak concurrency and startup/seek budgets against Docker QSV. Require repeatable playback without stalls, failed jobs or OOMs during playback, scan and backup overlap, with [C3 headroom](kubernetes-migration.md#acceptance-criteria). A synthetic single-stream pass is not a service pass. Rehearse with a disposable server identity, never a running production copy while Docker is live. If approved, use the shared steps below with acceleration set to None on the target, no GPU resource or plugin, and **skip A, B, C and host recovery**.
- **GPU:** pass A and B separately, prepare and cold-copy using the shared steps, pass C, then activate and verify. No gate substitutes for the next approval.
- **Capacity for either path:** the measured 3,878 MiB baseline plus 6,800 MiB of staged requests excluding Jellyfin, minus 1,152 MiB from the deployed Office/SABnzbd/Tautulli changes (512/192/192 MiB), gives 9,526 MiB. Projected 11 GiB allocatable is 10,285 MiB. Budget **512 MiB Jellyfin + 45 MiB GPU plugin if used + 128 MiB for one mover**: **74 MiB projected scheduling margin** on the GPU path. Remeasure live allocations after resizing; if requests or mover overlap don't fit, keep optional workloads off or defer. The request is provisional (Docker idle: 387 MiB program memory including swap plus 59 MiB kernel); so is the separate **2 GiB limit** against the 1,325 MiB Docker peak. Measure cgroup memory, including FFmpeg and cache, plus CPU, scratch, OOM/evictions and C3 node/host headroom at peak.

## Shared: prepare and cold-copy

Create a separate app following [Plex](../kubernetes/apps/plex): app-template 5.4.0, the exact [Docker image digest](../docker/jellyfin/compose.yml), UID/GID 1000, Restricted, Recreate, zero replicas, ClusterIP 8096 and `/health` probes. Scope Cilium ingress to the Gateway and Radarr/Sonarr TCP 8096; allow cluster DNS and public IPv4 HTTPS with private ranges excluded. Do not deny all ingress (it blocks kubelet probes). Retain the published HTTPS URL and stage but do not list either `media` route.

Use a retained 12 GiB `app-data` config claim and retained static NFS volumes matching Plex's export layout, **RW** `/data/media` and **RO** `/data/music`. Verify source ownership/readability and prove an isolated subtitle write/read/delete as the target UID/GID. Don't chown the NAS. Use disk-backed `/cache`, verify the resolved transcode path and size the ephemeral-storage request and cap from scratch, logs and writable-layer measurements. An `emptyDir` cap is not a reservation.

Stage a separate backup ExternalSecret using the existing `app-backups` fields and `refreshInterval: 24h`. Use Plex's Flux dependency, health check and store namespace pattern. Keep the ReplicationSource out until the claim is formatted and populated; zero replicas does not prevent a mover. Use a Snapshot source with `app-lvm` and UID/GID 1000. Keep its nightly schedule off until off-site restore passes.

Before copying, verify the approved path, storage and recovery access. Pause callbacks and writers, fence Docker Jellyfin against restart and redeploy, stop it cleanly and record the **cold-copy timestamp**. Snapshot affected NAS files. Follow the [restricted helper and cold tar procedure](media-cutover.md#restore-helper-and-cold-copy) for `/var/lib/docker/volumes/jellyfin-data/_data` (5.47 GiB); preserve numeric owners and [SQLite journals][sqlite]. Compare file counts/digests, DB integrity and app/plugin table counts offline; fail closed on unreadable files or parity failure. Remove the helper before starting a writer. Keep the cold Docker config intact. The Docker fence stays in force as long as Talos is the writer: **recheck after any VM 102 reboot or deployment**, not just handover. Neither RWO nor Recreate fences Docker or a helper.

**Before PCI handover or first target start**, with both writers stopped, take a fresh manual backup of the populated claim. Restore it to a separate claim and verify file and SQLite parity. Keep the nightly schedule off. The restore rule below applies at this gate as well as before DNS.

## GPU only: three gates

### A. Image upgrade; GPU stays on VM 102

**Go** only with approval for this cluster outage, independent Proxmox console access, a verified etcd recovery point and the prior boot image. Talos v1.15.0 (kernel 7.3.10-talos) has the [empty schematic][empty], neither `i915` nor `xe` loaded and no render node. Build an [Image Factory][factory] schematic with only `siderolabs/i915` for the [v1.15.0 modules and firmware][extension]. Use the [same-version upgrade][upgrade] through the [Talos tunnel](runbooks/install-cluster.md): `talosctl upgrade --talos-version v1.15.0 --schematic-id "$GPU_SCHEMATIC"`. This installs and reboots; rebooting the old image won't add the extension. Change neither PCI assignment.

**Pass** only with the expected schematic and extension, node Ready and schedulable, storage/platform healthy, and Docker Jellyfin still using QSV. Use A/B rollback if the image fails. Record the exact installer image for rebuilds; the stock ISO doesn't pin it. [Linux 7.3.10 knows the PCI ID][pci-id], not whether guest passthrough works. Let PCI discovery load `i915`; investigate binding/firmware before adding a [`KernelModuleConfig`][module]. Don't force `xe`.

### B. Docker's GPU consumers in software mode

**Go** only with approval for the affected Docker app outages and saved Compose settings. Jellyfin, Plex and Immich all map `/dev/dri`. Disable hardware acceleration **and remove the mapping** for any Plex or Immich instance staying on Docker; recreate only those containers while 102 still owns the GPU. **Pass** only after a forced Plex software transcode and an Immich software video job complete at representative load, or their moved replacements are proven and the Docker instances fenced. Jellyfin stays on QSV. If the gate fails, restore those Compose settings and stop.

### C. PCI handover

**Go** only after A and B pass and the owner approves the PCI reassignment and both VM outages. Verify the cold copy and separate restore, independent Proxmox shell/console, no parallel VM edits, the single-function IOMMU group, host `vfio-pci`, 103 OVMF/q35, no competing assignment or auto-start mechanism, and original `onboot: 1` for both VMs. Use a standalone [Intel device plugin v0.36.0][plugin] in a dedicated namespace permitting its host mounts, not a privileged Jellyfin container. Reserve one `gpu.intel.com/i915` for Jellyfin. Do not use app hostPath.

Shut down 102 using `qm shutdown 102` and 103 using normal draining `talosctl shutdown`. On the Proxmox host, use this Bash block in a dedicated session. A failed command stops that function or transfer block; **stop and inspect before continuing**. `qm pending` must show no additions/deletions (`new`/`del`); a parser mismatch also stops the procedure. The [Proxmox CLI][qm] exposes current and pending-effective config. Both views must match the expected **entire PCI slot list**. Inspect privately; don't dump configs into notes.

```bash
stopped() { [[ $(qm status "$1") == 'status: stopped' ]]; }
no_pending() {
  local view
  view=$(qm pending "$1") || return 1
  awk '/^cur onboot: / {seen=1} !/^cur / {bad=1} END {exit(!seen || bad)}' <<< "$view"
}
expect_config() {
  local vm=$1 pci=$2 boot=$3 current cfg slots onboot
  no_pending "$vm" || return 1
  for current in 1 0; do
    cfg=$(qm config "$vm" --current "$current") || return 1
    slots=$(awk '/^hostpci[0-9]+:/ {sub(/: host=/, ": "); print}' <<< "$cfg") || return 1
    onboot=$(awk '/^onboot:/ {print $2}' <<< "$cfg") || return 1
    [[ $slots == "$pci" && $onboot == "$boot" ]] || return 1
  done
}
audit() { expect_config 102 "$1" "$3" && expect_config 103 "$2" "$3"; }
old='hostpci0: 0000:00:02.0'
new='hostpci0: 0000:00:02.0,pcie=1'
(
  set -euo pipefail
  stopped 102 && stopped 103 || exit 1
  audit "$old" '' 1
  qm set 102 --onboot 0
  qm set 103 --onboot 0
  stopped 102 && stopped 103 || exit 1
  audit "$old" '' 0
  qm set 102 --delete hostpci0
  audit '' '' 0
  qm set 103 --hostpci0 0000:00:02.0,pcie=1
  audit '' "$new" 0
  qm start 103
  audit '' "$new" 0
  qm start 102
)
```

**Pass** only when both VMs recover, the Docker fence holds, and Talos has `i915`, successful firmware initialisation, a render node and one allocatable `gpu.intel.com/i915`. Check the allocated device's numeric GID; add it as a supplemental group only if needed. Restore saved `onboot` values after stable operation or recovery. Reconcile the managed VM 103 config without replacement; don't re-adopt VM 102 just to record detachment.

## Shared: activate, prove restore, then switch DNS

Start one replica only with the Docker fence in force and the helper gone. Test using a local port-forward before exposing routes. **CPU:** verify acceleration None and actual software encoding and playback within the agreed budgets; no GPU probes or operations. **GPU:** verify `vainfo` as UID 1000, forced QSV encode/seek, FFmpeg QSV evidence and no fallback. Both paths also need direct play, subtitle write/read/delete, a healthy configured transcode path and working app/plugin DBs. `/health` is not playback proof.

Before DNS, use a fresh [manual VolSync sync][triggers] with the app running. Confirm a fresh run, then restore that exact backup to a separate claim and check SQLite integrity, app/plugin data and representative state offline. Use the [media restore procedure](media-cutover.md#prove-the-real-state-backups); don't wait for a nightly run. After a successful off-site restore, replace the manual trigger with the 18:40 UTC nightly schedule. If keeping the schedule off, remove the temporary source rather than leaving an empty trigger (which syncs continuously).

**Restore rule at both gates:** only a confirmed Backblaze daily cap permits a provisional local restore instead of off-site proof. Take an `app-lvm` snapshot of the config claim (stopped for the first proof; running before DNS), restore it to a fresh 12 GiB claim using the [storage trial pattern](../kubernetes/apps/storage-trial/snapshot.yaml), and verify file and SQLite parity from the cold copy, or SQLite integrity and expected app/plugin state for the running snapshot. Any other backup failure, or failed local proof, blocks. Recovery is to the verified local snapshot time if cluster storage survives; otherwise it is to the last verified off-site point, or the Docker cold-copy time if none exists. Keep the cold Docker copy and verified local snapshot, and keep the nightly schedule off until a fresh off-site restore passes. Do not retire Docker's copy before then.

Give Radarr/Sonarr matching outbound TCP 8096 to the Jellyfin Service, change callbacks to `http://jellyfin.jellyfin.svc.cluster.local:8096`, test one from each, and keep the Docker HTTPS bridge for rollback. Stage HTTPS and redirect routes on `media`; check TLS, WebSockets, probes, provider access, proxy trust and intended network access before DNS. Follow the [media DNS pattern](media-cutover.md#plex-and-tautulli-dns) with `jellyfin: media_lan`. Direct 8096 and discovery-only client counts are unknown. Replace their saved URLs with HTTPS and prove playback; don't publish a raw port or discovery broadcast.

## Shared rollback

**Before first target start:** remove staged exposure and confirm the target is at zero and the helper is gone. CPU path: no VM or PCI step. GPU path: if PCI was edited, use host recovery below. On either path, restore the Docker DNS and callback settings if changed, re-enable only Docker Jellyfin on the untouched config, and verify QSV playback before resuming writes and automation.

**After first start:** freeze writes, remove routes, set zero replicas and verify the target process and any write-capable helper are gone. If the API is down, power off 103 from Proxmox and keep it off unless Docker is fenced and the target can be brought back under control. CPU path: restore Docker without changing PCI. GPU path: use host recovery below if the card moved. Restore Docker DNS, callbacks, bridge and only intended automation; test real playback. Before rebooting a target that may still think it owns Jellyfin, fence Docker again and recover 103 in isolation until zero replicas and no target writer are verified.

Returning to the old Docker config loses all post-cold-copy changes, including watched state, settings and auth, **unless this cutover's actual fenced target state is cold-copied back and verified before Docker starts**. A rehearsal is not a reverse copy. Keep the cold target copy and reconcile NAS subtitle sidecars separately; don't roll back the shared dataset.

## GPU only: host recovery if transfer fails

Use only Proxmox. Stop both VMs, using the console if 103 cannot boot or shut down; force-stop only as a last resort, with disk risk. Before any edit check both `no_pending` results, and both config views against the original/transfer inventory (each PCI slot list must be empty or exactly its expected `$old`/`$new`; only expected `onboot` states 0 or 1). Stop on anything unexpected. In the same Bash session (the helpers do not contact Talos), after these checks:

```bash
known_boot() { expect_config "$1" "$2" 0 || expect_config "$1" "$2" 1; }
recovery_state() {
  { known_boot 102 "$old" && known_boot 103 ''; } ||
  { known_boot 102 '' && known_boot 103 ''; } ||
  { known_boot 102 '' && known_boot 103 "$new"; }
}
(
  set -euo pipefail
  stopped 103 && stopped 102 || exit 1
  recovery_state
  qm set 103 --onboot 0
  qm set 102 --onboot 0
  stopped 103 && stopped 102 || exit 1
  if ! audit "$old" '' 0 && ! audit '' '' 0 && ! audit '' "$new" 0; then exit 1; fi
  if audit '' "$new" 0; then qm set 103 --delete hostpci0; fi
  if ! audit "$old" '' 0; then
    audit '' '' 0
    qm set 102 --hostpci0 0000:00:02.0
  fi
  audit "$old" '' 0
  qm start 102
)
```

This covers neither VM assigned and 103 not booting. If 102 won't start or QSV can't initialise, stop it and don't retry blindly. **Independent 103 recovery:** whether or not 102 starts, check both config views again (`audit "$old" '' 0` if 102 owns the card, `audit '' '' 0` if neither does), confirm 103 is stopped and GPU-free, then `qm start 103` **only if Jellyfin never ran there or Docker is demonstrably fenced**. No Talos API, Flux or boot of 102 is needed for this branch. Keep 103 off otherwise. If reverse reset failed and 102 also needs recovery, remove its verified assignment while stopped, audit both GPU-free before starting 102 and recover only proven CPU services. Escalate a GPU reset failure for a separately approved host power cycle; don't promise a config rollback restores QSV.

[empty]: https://factory.talos.dev/schematics/376567988ad370138ad8b2698212367b8edcb69b5fd68c80be1f2ec7d603b4ba
[factory]: https://docs.siderolabs.com/talos/v1.15/learn-more/image-factory
[extension]: https://github.com/siderolabs/extensions/blob/v1.15.0/drm/i915/pkg.yaml
[pci-id]: https://github.com/gregkh/linux/blob/v7.3.10/include/drm/intel/pciids.h
[upgrade]: https://docs.siderolabs.com/talos/v1.15/configure-your-talos-cluster/lifecycle-management/upgrading-talos
[module]: https://github.com/siderolabs/talos/blob/v1.15.0/website/content/v1.15/reference/configuration/runtime/kernelmoduleconfig.md
[plugin]: https://github.com/intel/intel-device-plugins-for-kubernetes/tree/v0.36.0/cmd/gpu_plugin
[triggers]: https://github.com/backube/volsync/blob/v0.17.0/docs/usage/triggers.rst
[sqlite]: https://www.sqlite.org/wal.html
[qm]: https://pve.proxmox.com/pve-docs/qm.1.html
