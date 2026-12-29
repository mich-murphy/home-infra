# Move the Intel graphics, Plex and Jellyfin

Plex and Jellyfin both convert video on the CPU's built-in Intel graphics, and
only one VM can hold that device. It moves from docker-host (VM 102) to Talos
(VM 103) once, and Plex, Tautulli and Jellyfin move in the same outage.

The outage takes every cluster app and docker-host offline. TrueNAS stays up.
Merging this guide approves none of it: the owner agrees the time first.

## Before the outage

1. Upgrade Talos to the image in [`talos/installer-image`](../talos/installer-image).
   This is a separate, earlier outage, so a bad image can't be confused with a
   bad graphics move. Save an etcd snapshot and the machine config first.
1. Create the Proxmox PCI mapping `intel-uhd770` for `0000:00:02.0`, and give the
   provisioning token `PVEMappingUser` on `/mapping/pci/intel-uhd770`. Proxmox
   lets only root assign a device by its raw address.
1. Check that both VMs open in the Proxmox console, and that `qm pending 102` and
   `qm pending 103` list no changes.
1. Choose a time that ends well before 02:30. The nightly VM backup can start a
   stopped VM. Merge nothing else and run no OpenTofu until the move is finished.
1. Check that docker-host has enough memory at its new size without Plex, Tautulli
   and Jellyfin. The cluster grows to 11 GiB in this outage, before they start.

## Copy the data

Follow the [shared steps](kubernetes-migration.md#how-one-app-moves), with the
[copy helper and comparison](media-cutover.md#restore-helper-and-cold-copy).

1. Set `restart=no` on Docker's Tautulli, Plex and Jellyfin, then stop them in that
   order.
1. Copy each app's settings volume into its empty claim, and compare the two. Copy
   Jellyfin's `jellyfin-data`, but not its cache.
1. Back up each claim, restore it to a separate claim, and compare again.

## Move the graphics

On the Proxmox host, shut down both VMs cleanly, then check them:

```sh
qm status 102
qm status 103
```

Continue only if both say `stopped`:

```sh
qm set 102 --delete hostpci0
qm set 103 --hostpci0 mapping=intel-uhd770,pcie=1,rombar=0 --memory 11264
qm config 102 | grep hostpci
qm config 103 | grep hostpci
qm start 103
```

After the change, only VM 103 may list the device. If docker-host is also changing size, set that here.

Start VM 102 once the cluster is healthy. Check that Docker's Plex, Tautulli and
Jellyfin are still stopped. The node must offer two `gpu.intel.com/i915` slots.

## Start the apps

1. Confirm again that the Docker originals are stopped, then merge the activation PR.
1. In Jellyfin, add `10.244.0.49/32` to the known proxies. The copied setting names
   Docker's network. Leave its other playback settings as they were copied.
1. Point Radarr, Sonarr, Seerr and Tautulli at
   `http://plex.plex.svc.cluster.local:32400`, and Radarr and Sonarr at
   `http://jellyfin.jellyfin.svc.cluster.local:8096`. Test each connection.
1. Run the checks below before switching DNS.

## Prove hardware conversion

Play a 4K HDR HEVC file at a lower quality in each app, seek, then play in both at
once. A listed device, or direct play, proves nothing. For each playback:

- **Jellyfin:** the FFmpeg log of the job that finished shows QSV decoding, the
  `h264_qsv` encoder and a hardware tone-mapping filter.
- **Plex:** the dashboard shows `(hw)` beside both the source and the output.
- **Both:** `drm-engine-video` rises in `/proc/<pid>/fdinfo` for that app's own
  transcoder, and the picture has normal colours.

Watch memory and scratch space throughout. Each app may use 20 GiB of scratch
space before Kubernetes stops it.

## Undo

1. Stop both cluster apps by reverting the activation PR. If the cluster can't be
   reached, keep VM 103 off.
1. Shut down both VMs, then give the graphics back:

   ```sh
   qm set 103 --delete hostpci0
   qm set 102 --hostpci0 0000:00:02.0
   qm start 102
   ```

1. Check that Docker's Jellyfin and Plex convert video in hardware, then restore
   their DNS names and callbacks.
1. Start VM 103 only when its copies of the apps can't run.

Anything watched or changed on the cluster since the copy is lost unless it's
copied back. The graphics may not reset cleanly between VMs. If docker-host can't
use them, only a Proxmox restart is left to try, and that also stops TrueNAS.
