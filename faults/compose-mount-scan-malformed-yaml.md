# YAML parse errors do not fail the mount checker

**Property:** [mount-scan-completeness](../antithesis/scratchbook/properties/mount-scan-completeness.md).
If the parser cannot read a Compose file, the mount checker must exit nonzero
without a success banner. It instead prints the yq parse error on stderr,
prints success on stdout, and returns status 0.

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
printf 'readable YAML\n'
printf 'services: {svc: {volumes: ["/srv/config:/config:ro"]}}\n' > "$file"
probe
printf 'malformed YAML\n'
printf '%s\n' 'services: [' '  x: ] ]' > "$file"
probe
BASH
```

Measured on `1980f86`, Bash 5.3.20 and yq-go 4.53.2 (streams combined, temporary
root replaced with `<root>`):

```text
readable YAML
Docker NFS rslave and Portainer bind-mount hygiene checks passed.
status=0
malformed YAML
Error: bad file '<root>/docker/app/compose.yml': yaml: while parsing a block mapping at <unknown position>: line 1, column 8: did not find expected key
Docker NFS rslave and Portainer bind-mount hygiene checks passed.
status=0
```

The [service enumeration](../tests/docker-mounts.sh#L39-L41) calls yq inside
process substitution. The parent sees an empty service list, not yq's
nonzero status, and concludes that no mount violated policy.
