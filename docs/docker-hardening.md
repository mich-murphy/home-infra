# Docker hardening policy

`tests/docker-hardening.sh` enforces this policy in CI. If you change an
exception, update the test and this page together.

To run the test locally, first export the placeholder variables from the **Render
Compose files** step in `.github/workflows/_quality-gate.yaml`. Without them,
Compose rejects the empty values before the test checks anything. Then run the
following command from the repository root:

```sh
nix shell .#docker-compose .#portainer-drift-tools --command tests/docker-hardening.sh
```

## Defaults

`tests/docker-hardening.sh` requires `no-new-privileges:true` and `cap_drop: [ALL]`
on every container that isn't in [Exceptions](#exceptions), and maintains the allow-list of
root-run entrypoint capabilities. Add a capability back only for a tested need.
Device mappings such as `/dev/dri` aren't capabilities and need their own
checks.

## Exceptions

The following table lists the services that need an exception:

| Service | Exception | Reason |
| --- | --- | --- |
| `traefik` | No `cap_drop: ALL` | Binds ports 80 and 443 |
| `portainer` | No `cap_drop: ALL` | Reaches the Docker socket directly |
| `pocket-id` | No `cap_drop: ALL` | Its entrypoint drops privileges itself |
| `immich-ml` | No `cap_drop: ALL` | Its health check fails |
| `nextcloud-office` | No `no-new-privileges`; Docker defaults plus `MKNOD` | Collabora's `coolforkit-caps` needs them |

## Verify an image change

Redeploy one stack at a time, then check the following:

1. `docker inspect` shows the intended `security_opt`, `cap_drop`, and
   `cap_add`.
1. Health and restart counts are stable, and the logs show no permission
   errors.
1. The HTTPS route and the main read and write path work.
1. GPU services complete a hardware transcode.
1. Root-run images start on an empty, throwaway volume.
