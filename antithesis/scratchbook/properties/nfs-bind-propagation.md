# nfs-bind-propagation

`tests/docker-mounts.sh:35-84` — Use --root and real yq-go on generated Compose. The checker sees raw source, not expanded environment variables. Exercise both owners and nearby local prefixes.

**Observation:** Check status and service-specific errors for short and long forms with missing, correct or different propagation. Change a single mount among otherwise valid volumes.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Observe the returned decision or process diagnostics in the driver. No production probe or distributed fault is needed.

**Open Questions:** None within this scope.
