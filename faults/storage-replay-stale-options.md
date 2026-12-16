# An interrupted play leaves live NFS flags stale after a successful replay

**Impact:** fstab and the running mount can disagree even after Ansible
reports no changes. The fixture uses a read-only transition to make the
difference observable, not to describe a production option change.

## Reproduce

This report describes `1843b2a4`. Use that revision for the original failure;
the same scenario now checks the [storage guards](../docs/docker-deployment.md#nfs-storage-guards).

Run the [disposable Ubuntu lab](../tests/storage/README.md) from the root:

```sh
nix shell .#storage-lab --command tests/storage/run.sh
```

In `test_replay_effective_state`, first confirm that an uninterrupted
`rw → ro → rw` sequence changes both the live mount and fstab. The
[barrier](../tests/storage/callback_plugins/barrier.py) terminates the
controller with status 75 on entry to the reload task, after persistence
and before remount. Replay the same desired options with no competing edits.

## Expected and observed

[Replay property](../antithesis/scratchbook/properties/replay-effective-state.md):
after successful replay, the requested mount should be read-only both on
disk and in the kernel. On Ubuntu 24.04 ARM64, Ansible Core 2.21.1 and
ansible.posix 2.2.2, the uninterrupted control reached read-only. At the
interruption the live mode was writable while fstab was read-only. The
replay returned success with `changed=0`, skipped the remount and left the
same target and source writable.

The [remount condition](../ansible/roles/docker-host/tasks/storage.yaml#L82-L95)
depends on an fstab change **in this play**. The previous process already
persisted the desired row, so that signal is absent on replay. No role
change was made as part of the experiment.
