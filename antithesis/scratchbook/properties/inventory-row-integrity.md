# inventory-row-integrity

`scripts/check-portainer-drift.sh:42-56` — Generate valid controls as well as single invalid edits. Distinguish missing fields from unknown paths; a generic nonzero exit is not proof of validation.

**Observation:** For missing, empty or duplicated fields require status 2 and the relevant diagnostic before set comparison. Vary row position and collisions independently of file presence.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Observe the returned decision or process diagnostics in the driver. No production probe or distributed fault is needed.

**Open Questions:** None within this scope.
