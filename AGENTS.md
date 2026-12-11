# Agent notes

- On or after 2026-12-14, check whether TrueNAS 25.10.9 (or 27.0.0) has been
  released to fix CVE-2026-99362 (NFS2ROOT) and CVE-2026-123007 /
  CVE-2026-123633 (nginx2root). Check the Goldeye release manifest at
  `https://update.sys.truenas.net/scale/TrueNAS-SCALE-Goldeye/manifest.json`
  and the [TrueNAS NFS2ROOT impact statement](https://security.truenas.com/scale/impact-statements/cve-2026-99362-nfs2root/).
  1. Keep the existing NFSv4.2 mounts on the Docker host and Proxmox; don't
     switch them to NFSv3.
  2. Once TrueNAS 25.10.9 (or a later fixed release) is available, prompt the
     user to upgrade TrueNAS from 25.04 and reboot it.
  3. After the upgrade is confirmed, update `docs/truenas-storage.md` with the
     new TrueNAS version.
  4. Clean up this check once the TrueNAS update has been applied: remove this
     note from `AGENTS.md`, and delete `AGENTS.md` if no other notes remain.
