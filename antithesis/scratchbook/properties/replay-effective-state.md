# replay-effective-state

`ansible/roles/docker-host/tasks/storage.yaml:36-95` — Use distinct active and retired paths. Qualify effective changes on an uninterrupted control and compare only supported live options. Retirement concerns fstab, not a promise to unmount.

**Observation:** Check desired fstab rows and effective live flags on all active targets, exact retired-row removal and unrelated rows unchanged. Interrupt before and after retirement, persistence and remount, then reconcile without competing changes.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Capture events at the operation boundary described above; sample-only health checks are insufficient.

**Open Questions:** None within this scope.
