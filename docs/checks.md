# Checks and CI

Continuous integration (CI) runs on pull requests. Ansible, Comments,
Docker, Kubernetes and Terraform run on every pull request to `main`.
Require their job checks in the branch ruleset. Do not add workflow path
filters to required checks: a skipped workflow leaves the check pending.
Other workflows may still filter by path.

To run the local hooks on every file, install
[prek](https://prek.j178.dev/), and then run `prek run --all-files` from the
development shell. Without arguments, `prek` checks only staged files. The
hooks don't run the property tests, so run those separately.

The required Comments job also runs the
[Hegel property tests](../tests/properties/README.md) on every pull request.
For storage changes, see the [storage lab](../tests/storage/README.md), which
CI doesn't run.
