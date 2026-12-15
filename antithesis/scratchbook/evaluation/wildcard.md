---
sut_path: /Users/michael/dev/home-infra
commit: 1980f86c3dcab1dcdcca0f1c992f768effb2e0e3
updated: 2026-12-16
external_references: null
scope_response: pending
---

# Wildcard evaluation

## Prioritized findings

1. **P0 · Check that Compose still points at the export Ansible manages.** `nfs-bind-propagation` accepts an `rslave` bind under `/mnt/` without joining it to `nfs_mounts`; the host guard only sees configured targets (`tests/docker-mounts.sh:35–84`, `ansible/roles/docker-host/defaults/main.yaml:38–53`). A one-sided path rename can pass both policies. For declared NFS consumers, resolve each rendered source to the deepest path-component mount root and compare `(export, relative subtree)` with the documented consumer contract, not merely any matching root. For Nextcloud, both web and cron must resolve to `slow/owncloud` plus `nextcloud-data`. Exercise paired and one-sided renames without changing propagation.
2. **P1 · Test Docker restart through its consumers, not just the daemon.** `daemon.yaml` applies config by restarting Docker; `docs/docker-deployment.md` documents why `init` binds `/run` instead of the socket inode. Once Docker is back with a new socket and the `init` containers have retained their IDs, redeploy one synthetic Git stack through Portainer with a new route/backend marker. Require the new marker through Traefik via the socket proxy; a preexisting route or a host `/version` response would not prove rediscovery.
3. **P1 · Verify restore ownership separately from project parity.** The live drift script compares distinct running project labels; it cannot distinguish the intended Portainer Git stack from a manually started project with the same name (`scripts/check-portainer-drift.sh`, `docs/docker-deployment.md`). In a disposable restore fixture, require one Portainer record per inventory entry with the expected repository/ref/Compose path, and witness that a Portainer update changes that project's revision marker. Include a same-label manual project with no Portainer record as a negative control.

## Passes

- `checkout-refresh` uses a fresh open in an unchanged container, so retaining an old file descriptor does not falsely fail the checkout contract. That says nothing about restore ownership.
- `export-only-writes` compares the intended export and the hidden local directory; it checks placement without claiming fsync durability. It complements the proposed configuration join rather than replacing it.

## Assumptions

- Static findings from local artifacts; the counterexamples and oracles are proposals, not runtime results. No existing SDK observations are recorded. External scope is pending.

## Open Questions

- Which `/mnt` binds are intentionally outside the role's NFS list, and where should their exceptions be declared?
- Is the socket handoff contract limited to supported live-restore restarts? Is Portainer Git restore ownership in scope, or is label parity the intended endpoint?
