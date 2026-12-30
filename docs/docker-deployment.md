# Docker deployment

Two controllers deploy the Docker host:

| Owner | Responsibility |
| --- | --- |
| Ansible `docker-host` role | Docker Engine, daemon and published-port policy, NFS mounts, `/srv/portainer`, and the `init` stack in `/srv/init` |
| Portainer | Every stack in `docker/portainer-stacks.yaml` |

Portainer, Beszel, and Pocket ID are stopped, with their containers and volumes
kept. Their `rollback` profile stops Ansible and Compose from starting them.

Ansible deploys the `init` stack because Portainer must exist first. An
inventory entry doesn't prove that Portainer owns the running stack. After a
restore, check the live state with `scripts/check-portainer-drift.sh`.

## NFS storage guards

The [storage role](../ansible/roles/docker-host/tasks/storage.yaml) keeps
Docker's soft startup dependencies. A failed export must not stop unrelated
containers. A bind can still open a local directory if both NFS and its
automount are absent, so protecting the mountpoint alone is insufficient.

**Before rollout**, check the local directories behind the configured
`/mnt` paths for misplaced data. The role expects direct children of
`/mnt` backed by ext4 or XFS on Ubuntu 24.04. The
[underlay guard](../ansible/roles/docker-host/files/protect-nfs-underlay.py)
uses a private mount namespace and a [nonrecursive bind](https://github.com/util-linux/util-linux/blob/v2.39.3/sys-utils/mount.8.adoc#L213)
of the parent to exclude NFS and autofs. It checks all trees for links
and special files, then sets and verifies [the immutable flag](https://github.com/tytso/e2fsprogs/blob/v1.47.0/misc/chattr.1.in#L174-L180)
on local directories and regular files, including existing bind sources.
It does not migrate data. Unsupported entries or filesystems stop the play.
An interruption while setting flags can leave partial protection; rerun
the role before relying on it. Check mode skips the scripts.

For recovery or retirement, stop affected writers, inspect the same private
local view, and verify the filesystem and path before copying out any data.
Only clear `+i` with `chattr -i` on reviewed local entries if necessary.
Never run it against the live export. Removing an fstab row does not clear
inode flags. Resolve conflicting files manually and reapply protection
before restarting workloads that still use the mount.

After fstab persistence the role reloads systemd even on replay. It starts
absent mounts via their generated units, leaves verified idle automounts
idle, and [checks live options](../ansible/roles/docker-host/files/reconcile-nfs.py)
on active NFS mounts. A remount uses the verified directory descriptor's
[Linux mount ID](https://github.com/torvalds/linux/blob/v6.8/fs/proc/fd.c#L59-L62)
and runs relative to that directory [without resolving the path again](https://github.com/util-linux/util-linux/blob/v2.39.3/sys-utils/mount.8.adoc#L319-L335).
A changed source or failed readback stops the play. Inspect the current
source before retrying; the intended fstab row may already be saved.
See the [disposable lab](../tests/storage/README.md) for regression cases.

## Shutdown order

Docker's `live-restore` setting is off, so Docker stops every container before
the network and the NFS mounts go away at shutdown. Restarting Docker therefore
restarts every app.

## Configure a Portainer Git stack

Create one Portainer Git stack for each inventory entry:

- **Repository**: `https://github.com/mich-murphy/home-infra.git`
- **Reference**: `refs/heads/main`
- **Compose path**: the entry's `compose_path`
- **Credentials**: Portainer's Git credential store
- **Environment**: the values that the stack's `compose.yml` requires
- **Updates**: Git polling or a webhook

Keep credentials, webhook tokens, and environment values in Portainer, never in
Git.

### Bind files from the checkout

Portainer deletes and clones the checkout again on each redeploy. Compose
doesn't recreate an unchanged container, so a `./` bind keeps pointing at the
deleted files.

If a stack binds files from the checkout, do the following:

1. Turn on **Enable relative path volumes**.
1. Set **Local filesystem path** to `/srv/portainer`.
1. Bind a stable parent directory read-only instead of a `./` path.
1. Turn off **Force redeployment**.

If you can't avoid a direct `./` bind, then confirm that the container is
recreated after every new clone.

## Docker socket access

- Portainer mounts the Docker socket directly. Treat Portainer administrator access as
  root access to the Docker host.
- Traefik reads the Docker API only through the socket proxy on an internal
  network.
- To reach the socket, mount the host's `/run` directory read-only and
  non-recursively. Don't bind `docker.sock` itself: `dockerd` recreates it on
  restart, and a container that keeps running stays on the old file.

## Network access

- The router lets MGMT, DFLT, and KDS reach the Docker host on TCP 443 only.
- In Traefik, the Portainer, TrueNAS, and Traefik dashboard routes use
  `mgmt-and-tailnet-only`, which restricts access to MGMT and administrator
  Tailscale devices. The Plex and Jellyfin routes have no allowlist. Every
  other app route uses `kds-media-only`, which blocks KDS.
- Ansible turns off Tailscale source NAT on the Docker host. With it on, Traefik
  sees every tailnet client as the Docker gateway, so an allowlist can't tell
  administrator devices from other tailnet users.
- Port 8096 for Jellyfin accepts connections only from the Tailscale range
  through `tailscale0`.
- Ansible allows only the addresses in `docker_published_ports` and
  `docker_tailscale_fallback_ports` through `DOCKER-USER`.
- Traefik holds `proxy` network aliases for the Pocket ID and Nextcloud host
  names, so Portainer OAuth 2.0 exchanges and Collabora
  callbacks stay inside Docker instead of hairpinning out.

## Update qBittorrent

Private trackers allow only specific qBittorrent versions. Renovate needs
Dependency Dashboard approval for every qBittorrent image update, digest
updates included. Before you approve one, check the allowed-client list of
every private tracker.
If any tracker doesn't allow the new version, keep the current pin.

## Monitoring

Beszel and its agents on Proxmox and the Docker host are stopped.
[Grafana](runbooks/monitoring.md) replaces most of it, but not temperatures or
per-disk activity. The rest of this section applies only if you start it again.

The agents were installed by hand. The hub has the fixed address `172.20.1.250`. The Ansible
`firewall` role lets only that address reach the agent on TCP 45876. Don't open
that port to the LAN.

The hub's login is in 1Password.

Beszel alerts on CPU, memory, disk, and down status. They don't cover backup
jobs, ZFS health, or SMART.

## Remove a stack

1. In Portainer, remove the stack and keep its volumes.
1. In one commit, delete the stack's directory and its
   `docker/portainer-stacks.yaml` entry.
1. On the Docker host, run `scripts/check-portainer-drift.sh`. Resolve any
   missing or unexpected project.
