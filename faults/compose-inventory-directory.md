# Inventory discovery mistakes `compose.yml` directories for files

**Property:** [inventory-file-kind](../antithesis/scratchbook/properties/inventory-file-kind.md).
Replacing a regular `compose.yml` with a same-name directory should report
its inventoried path as missing. A directory absent from inventory should
not be reported as an extra Compose file. The checker does the opposite in
both cases.

## Standalone reproduction

From the repository root, using the unchanged checker:

```bash
nix shell --offline .#portainer-drift-tools --command bash -s <<'BASH'
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
mkdir -p "$root/scripts" "$root/docker/app"
cp scripts/check-portainer-drift.sh "$root/scripts/"
file=$root/docker/app/compose.yml
inventory=$root/docker/portainer-stacks.yaml
probe() {
  if bash "$root/scripts/check-portainer-drift.sh" --source-only; then status=0; else status=$?; fi
  printf 'status=%s\n' "$status"
}
printf '%s\n' '{"stacks":[{"name":"app","compose_path":"docker/app/compose.yml"}]}' > "$inventory"
printf 'services: {}\n' > "$file"
printf 'inventoried regular file\n'
probe
rm "$file"
mkdir "$file"
printf 'inventoried directory\n'
probe
printf 'stacks: []\n' > "$inventory"
printf 'uninventoried directory\n'
probe
BASH
```

Measured on `1980f86` with yq-go 4.53.2 (no stderr):

```text
inventoried regular file
Portainer stack inventory covers every application Compose file.
status=0
inventoried directory
Portainer stack inventory covers every application Compose file.
status=0
uninventoried directory
Application Compose files missing from inventory:
docker/app/compose.yml
status=1
```

For the inventoried directory the expected output is
`Inventory paths without Compose files:` followed by `docker/app/compose.yml`
and status 1. For the uninventoried directory the expected status is 0 with
the same success message as the control. The [discovery command](../scripts/check-portainer-drift.sh#L58-L64)
selects by name and depth, not by file kind.
