---
sut_path: /Users/michael/dev/home-infra
commit: 1980f86c3dcab1dcdcca0f1c992f768effb2e0e3
updated: 2026-12-16
external_references: null
scope_response: pending
---

# Coverage Balance

The catalog is strongest on storage safety and local validation. The largest omissions are storage recovery from the consumer's point of view and correctness across deployment transitions.

## Prioritized findings

1. **P0 · Storage recovery and shared view (`export-only-writes`, `failed-job-progress`, `idle-expiry-continuity`).** Placement checks prior successful writes; daemon checks say nothing about usable storage. The SUT has five mounts and Nextcloud web/cron share a data bind, but the topology models one writer. After one export fails and returns, witness fresh write/read across two long-lived synthetic consumers of the same bind, with exact bytes independently confirmed on the intended export, no local fallback, and an unaffected export as a control.
2. **P1 · Multi-mount reconciliation and retirement (`guard-through-mutation`, `mount-replay-converges`).** `storage.yaml:36–95` removes retired fstab rows before the guard and uses a play-wide changed flag for remounts. The guard evidence excludes retirement and replay follows one target. Exercise active plus retired targets across interruption/refusal and a fresh play: verify exact retired-row removal, preservation of unrelated rows and mounts, and agreement of desired and effective state for each active target.
3. **P1 · Failed or interrupted redeploy (`checkout-refresh`, inventory checks).** The Git fixture checks a fresh open after successful redeploy; source-only inventory checks cannot detect mixed revisions or a failed deploy that never converges. With revisions that change both config and a persistent bind, interrupt replacement and restore the dependency; check revision agreement and expected data placement after reported success, and witness convergence on retry. Run this combined case only if the checkout variant gains an export.
4. **P1 · Boot ordering and fault-path reachability (catalog-wide).** Rendered `Wants`/`After` and one failed-job progress witness do not check that Docker starts only after requested jobs settle in a mixed-outcome boot. Compare host job and activation events. The 18 entries are 15 `Always`, 3 `Sometimes`, and no explicit reachability; require evidence that mixed job outcomes, expiry, and interruption after persistence were actually exercised before interpreting the corresponding checks.
5. **P2 · Portfolio weighting (catalog-wide).** Two comment-policy properties plus one diagnostic property compete for catalog attention with one checkout runtime property. Keep those checks local and prioritize the lifecycle gaps above. Proxmox, TrueNAS-specific behavior, and external DNS/image pulls are named in the SUT but absent from the proposed topology; don't count the local fixtures as coverage for those boundaries.

## Passes

- Both active and idle identity decisions have local checks; placement and stale-snapshot mutation have distinct runtime safety targets. Failed startup jobs and idle expiry cover different continuity risks, including the `df6bb41a` regression documented in the SUT analysis.
- The planned host/export and Portainer/Git variants cover distinct boundaries. Rendered bind and inventory policy checks complement runtime observations; they do not replace them. `existing-assertions.md` records no existing SDK instrumentation.

## Assumptions

- Static portfolio review only; the listed properties are proposals, not passing runtime tests. Synthetic consumers test bind semantics, not Nextcloud internals or TrueNAS durability. External scope is still pending.

## Open Questions

- Is isolated VM support available for real systemd/NFS/Docker event histories, and should the combined storage/redeploy case extend the topology?
- What service continuity is intended during a failed redeploy? Are guest migration, storage upgrades, or dependency outages in scope beyond the documented stand-ins? No external incident history was consulted.
