# A hash inside a YAML plain scalar is rejected as a comment

**Property:** [literal-comment-boundaries](../antithesis/scratchbook/properties/literal-comment-boundaries.md)
— `YAML plain` in [comments.test.js](../tests/properties/comments.test.js).
Reproduced against unchanged `1980f86c` with a standalone input.

## Reproduce from the repository root

```bash
nix shell .#ansible-lint --command bash -s <<'SH'
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
file="$dir/.ansible-lint"
printf '%s\n' 'value: tag#' > "$file"
python3 -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1])))' "$file"
scripts/check-comments.py "$file"
echo status=$?
SH
```

## Expected and observed

PyYAML 6.0.3 returns `{'value': 'tag#'}`. The hash is part of the scalar, not a separate comment. The checker should exit 0 without diagnostics.
Actual checker output (temporary directory abbreviated):

```text
…/.ansible-lint:1: comment rejected in YAML; encode the constraint or delete the comment (only bare http(s) URLs are allowed)
status=1
```

The [shared TOML/YAML scanner](../scripts/check-comments.py#L160-L214) treats every hash outside quoted strings as a comment start. In this YAML plain scalar the hash has no separating whitespace. This can reject a literal URL fragment in the lint configuration.
