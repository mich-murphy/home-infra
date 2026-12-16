# A missing automount lets a container write to the underlying disk

**Conditional finding:** Docker starts after a failed NFS job. If there is also
no automount over the local directory, a writable data subdirectory can
receive successful writes that will be hidden when the export returns.
This is not evidence that a routine server outage disables autofs.

## Reproduce

This report describes `1843b2a4`. Use that revision for the original failure;
the same scenario now checks the [storage guards](../docs/docker-deployment.md#nfs-storage-guards).

From the repository root, run the [isolated lab](../tests/storage/README.md):

```sh
nix shell .#storage-lab --command tests/storage/run.sh
```

Compare `test_export_only_writes` with `test_export_only_writes_without_automount`.
Both start with a successful warm write and use the same synthetic UID,
writable directories, container bind, role drop-in and rejected NFS connection.
Only the first starts the automount. Both confirm a failed mount job, a
responding daemon and the actual mount stack before creating the container.

## Expected and observed

[Placement property](../antithesis/scratchbook/properties/export-only-writes.md):
a failed bind is acceptable; a marker in the hidden local directory is not.
On Ubuntu 24.04 ARM64 with Docker CE 29.10.2:

```text
mounts=['autofs'] create=125 written=False local=False
mounts=[] create=0 written=True local=True
```

The [startup policy](../ansible/roles/docker-host/tasks/startup.yaml#L26-L45)
orders mount jobs but intentionally does not require their success. The
active automount intercepted the lookup in the control. Without that layer,
the same path named the underlying directory. The lab deliberately made it
writable; this does not establish deployed permissions or actual lost data.
