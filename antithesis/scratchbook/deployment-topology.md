---
sut_path: /Users/michael/dev/home-infra
commit: 1980f86c3dcab1dcdcca0f1c992f768effb2e0e3
updated: 2026-12-16
external_references: null
scope_response: pending
---

# Minimal environments by property

Run deterministic decisions locally first. No hosted environment has been
launched. A single environment for the entire homelab would obscure the
failure boundaries.

## Local

One checkout, Node with Hegel, Python with the repository's Ansible tools,
Bash and yq-go. Call the actual validators, evaluate the task expressions on
synthetic results and create disposable Compose trees. No Docker socket,
inventory host, external API, vault, real mount or cloud tenant needed.

## Runtime proposal, not built

- **driver** (one new test image, Python SDK client): issue numbered operations,
  collect event histories outside the client under test and verify outcomes.
  Catalog each unique slug as the assertion message. Record input generation,
  mount IDs, job results, process identities and byte hashes. Require setup
  complete only after verifying a clean baseline and an isolated backing store.
- **host** (one disposable Ubuntu 24.04 VM, not an ordinary Compose container):
  real systemd, Docker and role; a writer and a separate long-lived reader
  using the Nextcloud bind shape and synthetic UIDs. Record mount and job events on host and in the container.
  No production inventory. Keep an independent view of the underlying local
  directory before mounting. Stop rather than substitute a plain directory.
- **export** (one isolated Linux NFSv4.2 server, test data only): two distinct
  exports with different markers. Only host-to-export storage traffic should
  be disrupted. The driver needs an independent observation path to both.
  For the shared-view and mixed-boot cases put the control export on a
  second independently reachable server. Partition only the first endpoint
  and verify fresh control reads throughout. A shared partition is not a
  valid single-export trial. This cannot verify TrueNAS ACLs, durability or
  Nextcloud internals.
- **Checkout variant**: omit export; use the repository-pinned Portainer on
  the disposable host plus one local Git fixture service with two revisions.
  Observe a long-lived reader of the documented stable parent bind. Keep
  source, checkout and observed revisions distinct. Disable forced recreation;
  a changed reader ID invalidates the retained-bind experiment.

During faults check safety continuously. Capture before/after records around
both findmnt loops, persistence, daemon reload and remount; use a synchronized
pause or explicit process termination for interruption scenarios. Termination
is not assumed enabled. For progress, restore dependencies, stop competing
writers and use a terminal `eventually_` observation. A missing observation
is inconclusive for continuity, not a success. See [assertion semantics](https://antithesis.com/docs/product/writing_tests/assertions/).

## Assumptions

One writer/controller per experiment except explicit races. Qualify the observer
using directed source changes and control writes before varying timing. Record
job and daemon IDs before triggering a boot transaction, and measure baseline
times rather than treating idle expiry as an I/O deadline. No quorum or
replicated service is implemented here. Start with real Linux VMs for kernel
behaviour; a container-only simulation may study observation sequences, not
establish kernel semantics.

## Open Questions

Hosted support for the required kernel, systemd, NFS and nested runtime is
unverified. Use the isolated VM route if these requirements cannot be met.
