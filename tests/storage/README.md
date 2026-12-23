# Disposable storage lifecycle lab

This lab tests how the Docker host's storage role behaves when the Network File System (NFS) fails, in a
virtual machine (VM) that it deletes afterward. It's an integration suite,
separate from the [local property tests](../properties/README.md) that CI
requires.

## Before you begin

You need the following:

- Nix.
- A virtualization backend that Lima supports.
- Network access, for the Ubuntu image and guest packages.

## Run the lab

From the repository root, run the launcher:

```sh
nix shell .#storage-lab --command tests/storage/run.sh
```

To run one case, add its unittest name, such as
`StorageLifecycle.test_replay_effective_state`. A setup error or timeout isn't a
successful reproduction.

> [!WARNING]
> Run only the host launcher, never the guest scripts directly. The guest
> changes fstab, systemd, Docker, and NFS state as root.

[run.sh](run.sh) creates a fresh Lima home, boots the Ubuntu 24.04 template
in [plain mode](https://lima-vm.io/docs/config/plain/), copies only the
listed role files, collection versions, and lab code, and deletes the VM
on exit. It doesn't use the homelab inventory, the vault, a host socket, or a
host file system mount. You don't need a hosted Antithesis tenant.

## What the tests observe

[Provisioning](provision.sh) installs Ansible Core 2.21.1, the repository's
ansible.posix version, and the Docker packages from the role's install tasks.
The [play](play.yaml) imports the unmodified storage and startup tasks. The
only target is a synthetic NFSv4.2 export at `/mnt/lab`. The lab keeps
hard mounts, but turns off repeated initial mount attempts and shortens the
mount-job timeout to 10 seconds, to bound the outage fixture. These budgets and the
15-minute test limit are harness limits, not production guarantees.

One Linux kernel hosts both NFS client and server. The primary uses
loopback; the control client uses a separate network namespace and veth
pair to prevent NFS connection sharing. Only guest traffic to the primary
NFS endpoint is interrupted. A private bind at `/under` preserves a view
of the initially writable local directory even after mounting. Distinct identity
files verify the two views. Containers run a locally imported BusyBox
binary as UID 1234 with no network, using a data-subdirectory bind with
`rslave`, not actual Nextcloud.

The following table describes what each hypothesis checks:

| Hypothesis | Observation |
| --- | --- |
| Startup during outage | Warm write reaches the export. Restart Docker with the mount job failed. With autofs the bind fails; without it the container cannot write locally. |
| Interrupted reconciliation | Establish an uninterrupted read-only transition, then stop the controller after persistence. Replay must make both modes read-only. |
| Consumer recovery | Confirm the writer reached the operation, the primary rule dropped packets, a fresh control read succeeded, and the write remained pending. After healing, check the original containers, independent export bytes, and local view. |
| Change after inspection | Switch mounts after a successful source check. The replacement mount must keep its ID, source, and flags. |
| Change after pinning | Interpose a guest-only mount wrapper just before the actual remount. The replacement stays writable, the original becomes read-only, and the helper reports the switch. |

The [callback](callback_plugins/barrier.py) introduces interruptions at named
task boundaries. A missing checkpoint, failed control, or unexpected play
error invalidates a trial. [lifecycle.py](lifecycle.py) compares the observed
states, not just play exit codes. The three-second pending-write observation
and 120-second recovery bound are exploratory. Container and mount cleanup
separates cases; each launcher invocation starts a new guest.

## Before remediation (commit 1843b2a4, December 16, 2026)

The launcher on macOS ARM64 with Lima 2.1.3 ran Ubuntu 24.04 ARM64,
kernel 6.8.0-117-generic, Docker CE 29.10.2, and ansible.posix 2.2.2.
Five tests completed: two passed and three failed, with
no setup errors (exit 1). The recovery case counted 11 dropped packets;
the second consumer and the server saw the exact new bytes and the local
view did not. A separate fresh guest with Docker CE 29.10.2 reproduced the
same three failures. The image and guest package repositories can change.

## After remediation (December 16, 2026)

Two fresh guests with the same template, kernel, and Docker version passed
all six cases, including the five original assertions. Both runs reported:

```text
mounts=['autofs'] create=125 written=False local=False
mounts=[] create=0 written=False local=False
blocked_packets=11 control=ok reader=ok export=ok local=False
switched=352 192.0.2.1:/srv/other rw,relatime after=352 192.0.2.1:/srv/other rw,relatime
overmount=352 192.0.2.1:/srv/other rw,relatime after=352 192.0.2.1:/srv/other rw,relatime
```

Replay changed `live=rw fstab=ro` to `live=ro fstab=ro`. In the separate
late-switch case, only the pinned original changed to read-only. That case
calls the helper directly without persisting a change, so its fstab stays
writable. Mount IDs and packet counts need not repeat.

## Limitations

These tests exercise Docker daemon startup, not a whole-machine boot. The
absent-automount case assumes an additional failure and a pre-existing writable
directory. This is not proof of how often either happens. The fixture does
not reproduce TrueNAS ACLs, host crashes, ZFS durability, real application
identities, Portainer, or an independent storage server failure.
