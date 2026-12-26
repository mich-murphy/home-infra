# Recovery kit

A paper copy, kept outside the house, of what you need to get your data back without
the server, the laptop, or a 1Password login. This repository is public, so this page
lists what to print and never the values.

## What to print

| Item | Where it is now | Needed for |
| --- | --- | --- |
| 1Password Emergency Kit, account password, and recovery code | Your 1Password account | Everything else |
| Backblaze login and two-factor recovery codes | Your Backblaze account | Raising the download caps, or making a new key |
| Email login and recovery codes | Your email provider | Resetting any other account |
| GitHub, Cloudflare, and Tailscale recovery codes | Each account | Git, DNS, and remote access |
| `backblaze-home-files`: bucket, key ID, application key, encryption password, and salt | 1Password, `homelab` | Photos, Nextcloud files, audiobooks, and music |
| `app-backups`: bucket, password, key ID, and application key | 1Password, `home-kubernetes` | App data. Each volume's restic repository is `b2:<bucket>:apps/<volume claim name>`. |
| `talos-home-secrets` | 1Password, `homelab` | Rebuilding the cluster with the same identity |
| Ansible vault password | `ansible/.vaultpass` on the laptop | Router and host settings |

The encryption password and salt can't be reset. Without them, the files in Backblaze
can't be read by anyone.

Print the kit again whenever one of these values changes. Don't save it as a file or send
it to a shared printer that keeps copies.

## Restore files from Backblaze

You need a computer with [rclone](https://rclone.org/downloads/) and Bash. First raise the
[daily download caps](../truenas-storage.md#backblaze-caps).

1. Enter the values from the kit. Nothing shows as you type:

   ```bash
   {
     read -rsp 'Bucket: ' BUCKET; echo
     read -rsp 'Key ID: ' KEY_ID; echo
     read -rsp 'Application key: ' APP_KEY; echo
     read -rsp 'Encryption password: ' PASSWORD; echo
     read -rsp 'Encryption salt: ' SALT; echo
   }
   ```

1. Set up the connection for this shell only:

   ```bash
   export RCLONE_CONFIG_B2_TYPE=b2
   export RCLONE_CONFIG_B2_ACCOUNT="$KEY_ID"
   export RCLONE_CONFIG_B2_KEY="$APP_KEY"
   export RCLONE_CONFIG_FILES_TYPE=crypt
   export RCLONE_CONFIG_FILES_REMOTE="b2:$BUCKET"
   export RCLONE_CONFIG_FILES_FILENAME_ENCRYPTION=off
   export RCLONE_CONFIG_FILES_DIRECTORY_NAME_ENCRYPTION=false
   export RCLONE_CONFIG_FILES_PASSWORD="$(printf '%s' "$PASSWORD" | rclone obscure -)"
   export RCLONE_CONFIG_FILES_PASSWORD2="$(printf '%s' "$SALT" | rclone obscure -)"
   ```

1. List the folders, and then copy one:

   ```bash
   rclone lsd files:
   rclone copy files:nextcloud ./nextcloud --progress
   ```

The folders are `nextcloud`, `photos`, `audiobooks`, and `music`. File permissions aren't
restored. To get back a file that was changed or deleted in the last 30 days, add
`--b2-version-at` with a time from before the change.
