# mount-source-identity

`ansible/roles/docker-host/tasks/storage-state.yaml:38-64` — The assertion indexes registered arrays, not a lookup by path. Build distinct neighbours, exact matches and lookalikes. Existing fake findmnt fixtures cover a subset. Do not treat rc 1 as command success: the role interprets it as absence.

**Observation:** Compare the verdict per loop index to the generated mount identity, including nfs and nfs4. Permute neighbours and change stale fstab independently.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Observe the returned decision or process diagnostics in the driver. No production probe or distributed fault is needed.

**Open Questions:** None within this scope.
