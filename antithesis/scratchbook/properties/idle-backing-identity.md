# idle-backing-identity

`ansible/roles/docker-host/tasks/storage-state.yaml:20-64` — The live row alone carries no export identity. Pair it with the configured row at the same index; include foreign owners even with matching fstab. See ansible/tests/docker-host-storage.sh.

**Observation:** Compare the idle verdict with owner, fstab return code, filesystem and exact source identity. Mix stale, missing and matching configured rows among other mounts.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Observe the returned decision or process diagnostics in the driver. No production probe or distributed fault is needed.

**Open Questions:** None within this scope.
