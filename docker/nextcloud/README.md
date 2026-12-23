# Nextcloud

This stack runs Nextcloud and stores its data on the TrueNAS `slow/owncloud`
dataset. The app code, PostgreSQL, and Redis use local Docker volumes.

Ansible mounts the export at `/mnt/nextcloud` on the Docker host. Compose binds
`/mnt/nextcloud/nextcloud-data` to `/var/www/html/data`.

## Prepare storage

1. Export `slow/owncloud` read-write to the Docker host only. Map all access to
   the `nextcloud` user and group.
1. Run the `docker-host` role.
1. Confirm that the mount exists and that the management user can read and
   write to it:

   ```sh
   findmnt --mountpoint /mnt/nextcloud
   sudo -u MGMT_USER test -r /mnt/nextcloud
   sudo -u MGMT_USER test -w /mnt/nextcloud
   ```

   Replace `MGMT_USER` with the name of the management user.

Keep the SMB share off, and don't run ownCloud against this dataset.

## Set the environment

On the `nextcloud` Portainer stack, set every variable that `compose.yml` uses.
Use a separate random value for each password.

## Restore data

The following rollback points are from the move from ownCloud on
September 4, 2026:

- TrueNAS snapshot `slow/owncloud@pre-primary-data-20260904T122131Z`
- Host backup `/srv/migration-backups/owncloud-20260904T074701Z`

After you restore a file system, scan the files again:

```sh
docker exec --user www-data nextcloud php occ files:scan --all
```
