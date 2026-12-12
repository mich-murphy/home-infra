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
- On or after 2027-01-01, check whether Nextcloud has published the CVEs fixed
  by its December 2026 maintenance releases (35.0.4, 34.0.7, 33.0.12).
  Nextcloud publishes CVEs about 3 weeks after a release; see the
  [changelog](https://nextcloud.com/changelog/) and the
  [server security advisories](https://github.com/nextcloud/security-advisories/security/advisories).
  1. Confirm the fixed version of each advisory against the image pinned in
     `docker/nextcloud/compose.yml` (`35.0.4-apache` as of 2026-12-13).
  2. If an advisory needs a later 35.0.x, switch both `nextcloud` and
     `nextcloud-cron` to the latest fixed official `nextcloud:<version>-apache`
     image, pinned by tag plus the multi-arch index digest.
  3. Clean up this check once the pinned image fixes every published advisory:
     remove this note, and delete `AGENTS.md` if no other notes remain.
