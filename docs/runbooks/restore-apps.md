# Restore app data

Use this after a [rebuild](install-cluster.md#rebuild), or to put one app back to an earlier
night. It restores app volumes from Backblaze into the volumes the apps already use.

After a rebuild, every app starts empty, and its next nightly backup saves that empty copy.
The older backups are kept for 30 days, so always restore from a time before the rebuild.
Restore soon: until then, an empty app may let its first visitor set it up.

## Before you begin

- Raise Backblaze's [daily download caps](../truenas-storage.md#backblaze-caps).
- Set up the shell as in [Install the cluster](install-cluster.md#set-up-the-shell).
- Avoid 00:30 to 06:00, when the nightly backups run.

## Rehearse without replacing live data

Restore to a separate empty claim rather than to the live claim. Check space
for the claim, snapshot and mover cache, and use the mover settings from the
app's `backup.yaml`. Compare the restic snapshot ID saved by the backup mover
with the ID read by the restore mover: `restoreAsOf` alone does not prove which
snapshot was restored. A local storage snapshot does not prove off-site recovery.

## Restore a volume

1. List the volumes that have backups:

   ```sh
   kubectl get replicationsource -A
   ```

1. Name the volume, its app, and the Flux step that installs the app. `BEFORE` is a UTC time
   before the rebuild or the damage:

   ```sh
   NS=arrs SOURCE=radarr-data APP=radarr STEP=arrs BEFORE=2026-12-30T00:00:00Z
   ```

1. Stop the app, and stop Flux from starting it again. Keep `--field-manager=flux`: without it,
   Flux undoes the pause and can start the app during the restore. If the app has more than
   one deployment, all of them stop:

   ```sh
   kubectl -n flux-system patch kustomization "$STEP" --type merge --field-manager=flux -p '{"spec":{"suspend":true}}'
   kubectl -n "$NS" patch helmrelease "$APP" --type merge --field-manager=flux -p '{"spec":{"suspend":true}}'
   kubectl -n "$NS" scale deployment -l "app.kubernetes.io/instance=$APP" --replicas=0
   kubectl -n "$NS" wait pod -l "app.kubernetes.io/instance=$APP" --for=delete --timeout=5m
   ```

1. Restore the volume. This replaces its contents, and deletes files that aren't in the backup:

   ```sh
   kubectl -n "$NS" get replicationsource "$SOURCE" -o json |
     jq --arg before "$BEFORE" '{
       apiVersion,
       kind: "ReplicationDestination",
       metadata: {name: (.metadata.name + "-restore"), namespace: .metadata.namespace},
       spec: {
         trigger: {manual: "restore"},
         restic: ((.spec.restic | {repository, cacheStorageClassName, cacheCapacity,
             moverPodLabels, moverSecurityContext, moverResources}) + {
           destinationPVC: .spec.sourcePVC,
           copyMethod: "Direct",
           restoreAsOf: $before,
           enableFileDeletion: true
         })
       }
     }' | kubectl apply -f -
   kubectl -n "$NS" wait "replicationdestination/$SOURCE-restore" --timeout=60m \
     --for=jsonpath='{.status.lastManualSync}'=restore
   kubectl -n "$NS" get replicationdestination "$SOURCE-restore" \
     -o jsonpath='{.status.latestMoverStatus.result}{"\n"}'
   ```

   Continue only if it prints `Successful`. If the app has more volumes, restore them all from
   the same `BEFORE` time.

1. For Plex and Nextcloud, fix the [top folder](#top-folders).
1. Start the app:

   ```sh
   kubectl -n "$NS" patch helmrelease "$APP" --type merge --field-manager=flux -p '{"spec":{"suspend":false}}'
   kubectl -n flux-system patch kustomization "$STEP" --type merge --field-manager=flux -p '{"spec":{"suspend":false}}'
   kubectl -n "$NS" scale deployment -l "app.kubernetes.io/instance=$APP" --replicas=1
   ```

1. Check that the app shows your data. Then delete the restore job:

   ```sh
   kubectl -n "$NS" delete replicationdestination "$SOURCE-restore"
   ```

## Top folders

A restore doesn't set the owner and mode of a volume's top folder. Most apps don't mind. For
these, set them from a root pod that mounts the volume, before you start the app. Don't use
`-R`:

| Volume | Owner | Mode |
| --- | --- | --- |
| `plex-data` | `1000:1000` | `755` |
| `nextcloud-html` | `33:33` | `1777` |
| `nextcloud-database` | `999:999` | `1777` |
| `nextcloud-cache` | `999:999` | `755` |

## Data restored another way

- **Immich's database** comes from the nightly dump beside the photos on TrueNAS. Follow
  [Immich's restore steps](https://docs.immich.app/administration/backup-and-restore/).
- **Photos, Nextcloud files, audiobooks, and music** are on TrueNAS, so a cluster rebuild
  doesn't touch them. If TrueNAS is lost, use the
  [recovery kit](recovery-kit.md#restore-files-from-backblaze). Restore Nextcloud's files and
  volumes from the same night.
- **The Tailscale router** has no backup. [Approve it again](gateways.md#away-from-home).
