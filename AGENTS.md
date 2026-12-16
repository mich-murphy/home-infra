# Agent notes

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
