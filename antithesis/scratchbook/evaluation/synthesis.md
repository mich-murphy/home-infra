---
sut_path: /Users/michael/dev/home-infra
commit: 1980f86c3dcab1dcdcca0f1c992f768effb2e0e3
updated: 2026-12-16
external_references: null
scope_response: pending
---

# Evaluation decisions

The four reviews in this directory assess the initial 18 entries, before
the following changes. The [catalog](../property-catalog.md) is authoritative.

## Refinements

- [Fit](antithesis-fit.md): use an invariant for every fresh read after
  successful redeploy. Pair progress witnesses with per-replay effective-state
  checks. Keep deterministic validators in Hegel. Establish directed VM
  controls before exploring timings.
- [Implementability](implementability.md): qualify a pinned local view, an
  independent export reader and a pre-subscribed job trace. A hung write or
  lost observation is not a pass. Barrier the source switch before releasing
  the role. Avoid unrelated changes during replay. Keep the reader container
  identity stable; no forced recreation.

## Gaps filled

- [Balance](coverage-balance.md): added shared consumer recovery, per-job boot
  ordering, active/retired state after replay and reachability of the fault
  windows. Included interrupted checkout replacement and retry. This does not
  assert service continuity during an unsuccessful redeploy. Retry liveness
  and joint checkout-revision/data-placement verification remain deferred:
  fresh opens after reported success cannot detect a retry that never succeeds.
- [Wildcard](wildcard.md): joined the actual Nextcloud web and cron binds to
  the role's rendered NFS exports. This tests the documented dataset rather
  than assuming every path under /mnt is managed.
- Independent contract review added probe errors, file kind, incomplete scans,
  project label sets and agreement of the two comment CLI paths. The new cases
  use the same local and VM boundaries as the initial portfolio.

## Bias and assumptions

The suite favors offline decisions and storage lifecycle over third-party
service behavior. This is visible in the split between executable tests and VM
proposals. Matching labels do not demonstrate Portainer ownership. Recovery of
the daemon does not demonstrate route rediscovery. Neither a production control
plane nor a combined checkout/storage outage is modeled.

## Open Questions

Should a future disposable integration environment also cover restore
ownership and route rediscovery? That needs a real Portainer Git record,
the proxy and a synthetic backend, not just more label fixtures. A positive
control would update one revision and observe its new route marker; a manual
same-name project is the ownership negative control.
