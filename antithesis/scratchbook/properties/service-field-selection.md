# service-field-selection

`ansible/group_vars/routeros.yaml:55-66` and `ansible/roles/routeros/tasks/services.yaml:23-33` — The localhost version play specifies both names. Test the expression only; do not contact a router or infer acceptance by the external API.

**Observation:** Compare the derived string with address below 7.24 and available-from at and above it. Vary patch, omitted patch and suffix independently of the release decision.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Observe the returned decision or process diagnostics in the driver. No production probe or distributed fault is needed.

**Open Questions:** None within this scope.
