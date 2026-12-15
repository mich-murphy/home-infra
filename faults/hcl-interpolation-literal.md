# HCL interpolation mistakes literal markers for comments

**Property:** [literal-comment-boundaries](../antithesis/scratchbook/properties/literal-comment-boundaries.md)
— `HCL interpolation` in [comments.test.js](../tests/properties/comments.test.js).
Reproduced against unchanged `1980f86c` with a standalone input.

## Reproduce from the repository root

```bash
nix shell .#ansible-lint .#terraform-config-tools --command bash -s <<'SH'
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
file="$dir/main.tf"
printf '%s\n' 'locals { value = "${upper("#")}" }' > "$file"
hcl2json "$file"
scripts/check-comments.py "$file"
echo status=$?
SH
```

## Expected and observed

hcl2json 0.6.9 parses the expression with a string argument containing `#`. There is no source comment. The checker should exit 0 without diagnostics.
Actual checker output (temporary directory abbreviated):

```text
…/main.tf:1: comment rejected in Terraform/HCL; encode the constraint or move to docs/ (only bare http(s) URLs are allowed)
status=1
```

The quoted-string loop in [scan_hcl](../scripts/check-comments.py#L49-L64) stops at the first inner quote. It resumes scanning at the literal hash without tracking the interpolation expression. Valid template expressions can therefore block a change.
