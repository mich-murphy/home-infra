# The mount checker reports success when the `docker` directory is missing

**Property:** [mount-scan-completeness](../antithesis/scratchbook/properties/mount-scan-completeness.md).
When the requested tree has no `docker` directory, the scan must exit nonzero
without a success banner. `find` reports the missing path but the checker
returns status 0 and prints success.

## Standalone reproduction

From the repository root, using the unchanged checker:

```bash
nix shell --offline .#portainer-drift-tools --command bash -s <<'BASH'
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
probe() {
  if bash tests/docker-mounts.sh --root "$root"; then status=0; else status=$?; fi
  printf 'status=%s\n' "$status"
}
printf 'missing docker directory\n'
probe
mkdir "$root/docker"
printf 'existing empty docker directory\n'
probe
BASH
```

Measured on `1980f86`, Bash 5.3.20 and yq-go 4.53.2 (streams combined, temporary
root replaced with `<root>`):

```text
missing docker directory
find: <root>/docker: No such file or directory
Docker NFS rslave and Portainer bind-mount hygiene checks passed.
status=0
existing empty docker directory
Docker NFS rslave and Portainer bind-mount hygiene checks passed.
status=0
```

[`check_repo`](../tests/docker-mounts.sh#L81-L94) consumes `find | sort` in a
process substitution. With no files read, the loop leaves `failed` at 0 and
does not propagate the producer's failure.
