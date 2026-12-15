# idle-expiry-continuity

`ansible/tests/docker-host-startup.yaml:66-86` — Commit df6bb41a changed the unit dependency shape. Capture systemd events continuously through expiry; a later successful ping alone could mask a restart.

**Observation:** Across confirmed idle unmount, the daemon invocation ID is unchanged and the stop-event history is empty. Release readers, observe expiry, then access the share again. Exclude injected daemon restarts.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Capture events at the operation boundary described above; sample-only health checks are insufficient.

**Open Questions:** None within this scope.
