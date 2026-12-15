# The YAML scanner treats block scalar content as a comment

**Property:** [literal-comment-boundaries](../antithesis/scratchbook/properties/literal-comment-boundaries.md)
— `YAML block` in [comments.test.js](../tests/properties/comments.test.js).
Reproduced against unchanged `1980f86c` with a standalone input.

## Reproduce from the repository root

```bash
nix shell .#ansible-lint --command bash -s <<'SH'
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
file="$dir/.ansible-lint"
printf '%s\n' 'value: |' '  #' > "$file"
python3 -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1])))' "$file"
scripts/check-comments.py "$file"
echo status=$?
SH
```

## Expected and observed

PyYAML 6.0.3 returns `{'value': '#\n'}`. The indented hash is the string's content. The checker should exit 0 without diagnostics.
Actual checker output (temporary directory abbreviated):

```text
…/.ansible-lint:2: comment rejected in YAML; encode the constraint or delete the comment (only bare http(s) URLs are allowed)
status=1
```

The [shared scanner](../scripts/check-comments.py#L160-L214) tracks quotation marks but not indentation or the block header. An indented hash inside block content is data even at the beginning of a line. This is distinct from a hash embedded in a plain scalar.
