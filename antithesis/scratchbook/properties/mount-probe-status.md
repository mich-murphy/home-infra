# mount-probe-status

`ansible/roles/docker-host/tasks/storage-state.yaml:2-36` — Evaluate both failed_when expressions with synthetic command results. The guard interprets live status 1 as absent. Whether a real findmnt error can also yield 1 is unverified; this property checks policy only.

**Observation:** For each of the live and configured probes, failed_when must reject every command status except 0 and 1. Vary probe and return code independently of filesystem state.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Observe the returned decision or process diagnostics in the driver. No production probe or distributed fault is needed.

**Open Questions:** None within this scope.
