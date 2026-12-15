# checkout-refresh

`docs/docker-deployment.md:28-43` and `docs/recyclarr.md:31-46` — Use two distinct byte sequences and record container identity. A held file descriptor can legitimately retain the old inode; only a fresh open tests the documented layout. Disallow forced recreation. Interrupt replacement, retry to a known final revision and sample every fresh open after reported success.

**Observation:** After replacement and successful redeploy, a fresh open in the unchanged container returns the new revision marker. Replace the checkout while the consumer is running; reopen after completion.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Capture events at the operation boundary described above; sample-only health checks are insufficient.

**Open Questions:** None within this scope.
