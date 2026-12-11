# Nextcloud

Nextcloud stores its data on the TrueNAS `slow/owncloud` dataset. Ansible
mounts the export at `/mnt/nextcloud` on the Docker host. Compose binds
`/mnt/nextcloud/nextcloud-data` to `/var/www/html/data`. The app code,
PostgreSQL, and Redis use local Docker volumes.

## Prepare storage

1. Export `slow/owncloud` read-write to the Docker host only. Map all access to
   the `nextcloud` user and group.
1. Run the `docker-host` role.
1. Confirm the mount:

   ```sh
   findmnt --mountpoint /mnt/nextcloud
   sudo -u <mgmt-user> test -r /mnt/nextcloud
   sudo -u <mgmt-user> test -w /mnt/nextcloud
   ```

Keep the SMB share off, and don't run ownCloud against this dataset.

## Set the environment

Set every variable that `compose.yml` uses on the `nextcloud` Portainer stack.
Use a separate random value for each password. On first install, the
post-installation hook in `compose.yml` checks the data directory, sets cron
background jobs, installs Nextcloud Office and TOTP, and sets the Collabora URLs.

## Restore data

Rollback points from the 2026-09-04 move from ownCloud:

- TrueNAS snapshot `slow/owncloud@pre-primary-data-20260904T122131Z`
- Host backup `/srv/migration-backups/owncloud-20260904T074701Z`

After any file system restore, scan the files again:

```sh
docker exec --user www-data nextcloud php occ files:scan --all
```
