# `rslave` lets a non-bind `/mnt/` mount pass

**Property:** [nfs-bind-propagation](../antithesis/scratchbook/properties/nfs-bind-propagation.md).
A long literal `/mnt/` mount must have both `type: bind` and
`bind.propagation: rslave`. With `type: volume` the checker should reject
and identify the service and source. Instead it exits 0 when `rslave` is
present. Without `rslave` it exits 1 and identifies the mount, but following
its propagation advice alone produces the false pass.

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
      - type: volume
        source: /mnt/media
        target: /data
YAML
printf 'type volume without propagation\n'
probe
printf 'type volume with rslave\n'
printf '        bind:\n          propagation: rslave\n' >> "$file"
probe
printf 'type bind with rslave\n'
sed 's/type: volume/type: bind/' "$file" > "$root/control.yml"
mv "$root/control.yml" "$file"
probe
BASH
```

Measured on `1980f86`, Bash 5.3.20 and yq-go 4.53.2 (stdout and stderr combined):

```text
type volume without propagation
app/svc: NFS bind '/mnt/media' must set bind.propagation: rslave (got 'unset')
status=1
type volume with rslave
Docker NFS rslave and Portainer bind-mount hygiene checks passed.
status=0
type bind with rslave
Docker NFS rslave and Portainer bind-mount hygiene checks passed.
status=0
```

The [long branch](../tests/docker-mounts.sh#L61-L68) checks propagation without
checking `vtype` for `/mnt/`; it uses `vtype` only for the relative-path rule.
This is a checker result, not evidence that Docker accepts the invalid volume.
