# A replacement NFS mount receives options intended for the previous export

**Impact:** a controller acting on a stale inspection can change the mode
of an unrelated mount at the same path. This test changed a synthetic
foreign mount from writable to read-only, not the contents of the export.

## Reproduce

This report describes `1843b2a4`. Use that revision for the original failure;
the same scenario now checks the [storage guards](../docs/docker-deployment.md#nfs-storage-guards).

From the repository root run the [isolated lab](../tests/storage/README.md):

```sh
nix shell .#storage-lab --command tests/storage/run.sh
```

In `test_source_switch`, the initial live mount matches the intended source.
Immediately after the [role's source check](../ansible/roles/docker-host/tasks/storage-state.yaml#L38-L64),
the [barrier](../tests/storage/callback_plugins/barrier.py) unmounts it and
binds the second NFS mount at the same target. It records the replacement's
ID, source and flags before the play can persist the option change.

## Expected and observed

[Mutation property](../antithesis/scratchbook/properties/guard-through-mutation.md):
refuse the change or leave the replacement untouched. Instead the play
succeeded and the replacement retained its identity but became read-only.
One Ubuntu 24.04 ARM64 run with Ansible Core 2.21.1 and ansible.posix 2.2.2
reported (mount IDs vary):

```text
switched=386 192.0.2.1:/srv/other rw,relatime after=386 192.0.2.1:/srv/other ro,relatime
```

The [remount loop](../ansible/roles/docker-host/tasks/storage.yaml#L82-L95)
selects the path from the saved probe result. The second export's identity
marker and flag comparison distinguish a real change from a stale log line.
This is a directed interleaving, not a measurement of its frequency.
