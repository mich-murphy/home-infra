# Explicit long binds can bypass the checkout-relative check

**Property:** [checkout-bind-ownership](../antithesis/scratchbook/properties/checkout-bind-ownership.md).
An application stack's explicit `type: bind` with source
`config/settings.yml` names a relative path, just as `./config/settings.yml`
does; it isn't an untyped short-syntax volume name. The local checker should
reject both and identify the application service on stderr, while allowing
init to use either form. It accepts the path without the `./` prefix.

## Standalone reproduction

From the repository root, using the unchanged checker:

```bash
nix shell --offline .#portainer-drift-tools --command bash -s <<'BASH'
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
for owner in app init; do
  rm -rf -- "$root/docker"
  mkdir -p "$root/docker/$owner"
  for source in config/settings.yml ./config/settings.yml; do
    printf '%s %s\n' "$owner" "$source"
    cat > "$root/docker/$owner/compose.yml" <<YAML
services:
  svc:
    volumes:
      - type: bind
        source: $source
        target: /config/settings.yml
        read_only: true
YAML
    if bash tests/docker-mounts.sh --root "$root"; then status=0; else status=$?; fi
    printf 'status=%s\n' "$status"
  done
done
BASH
```

Measured on `1980f86`, Bash 5.3.20 and yq-go 4.53.2 (stdout and stderr combined):

```text
app config/settings.yml
Docker NFS rslave and Portainer bind-mount hygiene checks passed.
status=0
app ./config/settings.yml
app/svc: relative bind './config/settings.yml' breaks when Portainer reclones the Git stack; use inline configs or a stable read-only bind under /srv/portainer/portainer-compose-unpacker/stacks
status=1
init config/settings.yml
Docker NFS rslave and Portainer bind-mount hygiene checks passed.
status=0
init ./config/settings.yml
Docker NFS rslave and Portainer bind-mount hygiene checks passed.
status=0
```

[`is_relative_path`](../tests/docker-mounts.sh#L28-L31) recognizes only dot,
parent and their slash-prefixed descendants, including when the mount is
already identified as a bind. This measures the checker, not a redeploy.
