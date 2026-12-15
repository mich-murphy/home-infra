# boot-job-order

`ansible/roles/docker-host/tasks/startup.yaml:26-45` — Subscribe before starting the transaction and require a complete host event trace, including failures. A missing event invalidates the trace.

**Observation:** In the same boot compare daemon startup against the last success or failure event for the requested job IDs. Mix slow, failed and successful exports during one startup.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Capture events at the operation boundary described above; sample-only health checks are insufficient.

**Open Questions:** None within this scope.
