# failed-job-progress

`ansible/roles/docker-host/tasks/startup.yaml:26-59` — Wants is intentional; After orders jobs. Record job ID, result and daemon activation rather than measuring a fixed delay. Exclude unrelated startup failures and distinguish provisioning from boot.

**Observation:** Observe a failed job followed by an active daemon answering a local version query in that boot. Boot with one unavailable export; let the job finish before the quiet observation.

**Instrumentation:** Sometimes is missing (see [scan](../existing-assertions.md)).
Capture events at the operation boundary described above; sample-only health checks are insufficient.

**Open Questions:** None within this scope.
