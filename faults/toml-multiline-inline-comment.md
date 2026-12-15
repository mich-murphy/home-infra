# A trailing quote in a TOML multiline value hides a real comment

**Property:** [literal-comment-boundaries](../antithesis/scratchbook/properties/literal-comment-boundaries.md)
— `TOML inline comment after multiline quotes` in [comments.test.js](../tests/properties/comments.test.js).
Reproduced against unchanged `1980f86c` with a standalone input.

## Reproduce from the repository root

```bash
nix shell .#ansible-lint --command bash -s <<'SH'
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
file="$dir/x.toml"
printf '%s\n' 'value = """abc"""" # note' > "$file"
python3 -c 'import sys,tomllib; print(tomllib.load(open(sys.argv[1],"rb")))' "$file"
scripts/check-comments.py "$file"
echo status=$?
SH
```

## Expected and observed

Python 3.13 tomllib returns `{'value': 'abc"'}`. The fourth quote completes the delimiter after a literal quote; `# note` is a prose comment. The checker should reject the comment on line 1 and exit 1.
Actual checker output:

```text
status=0
```

The [multiline loop](../scripts/check-comments.py#L169-L201) consumes the first three closing quotes. The fourth starts a new apparent string that absorbs the comment to end of line. A real policy violation goes unreported.
