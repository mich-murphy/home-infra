# literal-comment-boundaries

`scripts/check-comments.py:29-279,316-375` — Self-tests distinguish bare URLs, prose, heredoc bodies, the first cloud-config line and the Python shebang. Generate legal snippets by construction. Keep YAML scalar semantics distinct from TOML and line-only formats.

**Observation:** Compare reported line numbers and kinds against generated literal and comment spans in each supported syntax. Vary interpolation, delimiters, escaping, multiline boundaries and trailing comments.

**Instrumentation:** Always is missing (see [scan](../existing-assertions.md)).
Observe the returned decision or process diagnostics in the driver. No production probe or distributed fault is needed.

**Open Questions:** None within this scope.
