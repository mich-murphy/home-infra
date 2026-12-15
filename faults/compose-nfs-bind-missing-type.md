# A long `/mnt/` mount with no type bypasses the propagation check

**Property:** [nfs-bind-propagation](../antithesis/scratchbook/properties/nfs-bind-propagation.md).
The literal `/mnt/media` source requires an explicit `type: bind` and
`bind.propagation: rslave`. With neither present the checker should exit 1 and
identify `app/svc` and `/mnt/media` on stderr. Instead it exits 0 with a success
message and no stderr.

## Standalone reproduction

From the repository root, using the unchanged checker:

```bash
nix shell --offline .#portainer-drift-tools --command bash -s <<'BASH'
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
mkdir -p "$root/docker/app"
file=$root/docker/app/compose.yml
probe() {
  if bash tests/docker-mounts.sh --root "$root"; then status=0; else status=$?; fi
  printf 'status=%s\n' "$status"
}
cat > "$file" <<'YAML'
services:
  svc:
    volumes:
      - source: /mnt/media
        target: /data
YAML
printf 'missing type\n'
probe
printf 'explicit bind, still missing propagation\n'
sed 's/- source: /- type: bind\n        source: /' "$file" > "$root/control.yml"
mv "$root/control.yml" "$file"
probe
BASH
```

Measured on `1980f86`, Bash 5.3.20 and yq-go 4.53.2 (stdout and stderr combined):

```text
missing type
Docker NFS rslave and Portainer bind-mount hygiene checks passed.
status=0
explicit bind, still missing propagation
app/svc: NFS bind '/mnt/media' must set bind.propagation: rslave (got 'unset')
status=1
```

The [checker](../tests/docker-mounts.sh#L48-L75) emits tab-separated fields but
reads them with whitespace `IFS`. Bash collapses the consecutive tabs at the
empty `type` field: `/mnt/media` lands in `vtype`, leaving `source` empty. This
is a local policy-check bypass, not evidence that Docker accepts a missing type.
