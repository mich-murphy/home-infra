# Checks and CI

Continuous integration (CI) runs on pull requests. Most workflows in
`.github/workflows/` run one check from `_quality-gate.yaml`, and only when the
pull request changes their paths. The Comments and
Kubernetes workflows run on every pull request to `main`. The Renovate
workflows are separate.

To run the local hooks on every file, install
[prek](https://prek.j178.dev/), and then run `prek run --all-files` from the
development shell. Without arguments, `prek` checks only staged files. The
hooks don't run the property tests, so run those separately.

The required Comments job also runs the
[Hegel property tests](../tests/properties/README.md) on every pull request.
For storage changes, see the [storage lab](../tests/storage/README.md), which
CI doesn't run.
