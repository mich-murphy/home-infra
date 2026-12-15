# reconciliation-windows

`ansible/roles/docker-host/tasks/storage.yaml:47-95` and `ansible/roles/docker-host/tasks/startup.yaml:26-45` — Use slug plus window name for each unique message. Instrument the host observer at the actual transition, not the driver request.

**Observation:** Emit separate Reachable events for post-persist interruption, switched source, mixed boot outcomes, confirmed expiry and export loss during bind creation. Use directed barriers first, then vary delays.

**Instrumentation:** Reachable is missing (see [scan](../existing-assertions.md)).
Capture events at the operation boundary described above; sample-only health checks are insufficient.

**Open Questions:** None within this scope.
