# condition-diagnostics

`ansible/tests/check-assert-expressions.py:17-59,85-113` — Commit 86d65282 shows a real quote correction. Feed parsed YAML, including singleton conditions and mixed lists. Test type and mapping diagnostics rather than Jinja truth values.

**Observation:** Compare the diagnostic multiset to generated non-string, non-boolean entries across supported containers and both assert keys. Move tasks through handlers and nested recovery blocks; quote a colon-space expression.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Observe the returned decision or process diagnostics in the driver. No production probe or distributed fault is needed.

**Open Questions:** None within this scope.
