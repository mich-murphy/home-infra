---
sut_path: /Users/michael/dev/home-infra
commit: 1980f86c3dcab1dcdcca0f1c992f768effb2e0e3
updated: 2026-12-16
external_references: null
scope_response: pending
---

# Existing assertions

No Antithesis SDK instrumentation found. At the revision above,
`git grep -inE 'antithesis|assert[._]?(always|sometimes|reachable|unreachable)' HEAD -- ':!ansible/group_vars/secrets.yaml'`
returned no matches. No SDK dependency appears in the development flake.

Ansible's storage-state assert, the startup playbook assertions, the condition
checker's negative fixtures, shell exit codes and comment self-tests are
ordinary local checks, not SDK events. Every SDK observation in this book is
proposed, including when the underlying predicate already exists.

## Assumptions

Tracked, non-vault source only. Deployment images and ignored state are not part of this scan.

## Open Questions

None for this revision.
