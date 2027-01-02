# OpenEBS upgrades

When upgrading LVM LocalPV, check whether the stable release includes
[thin-pool retention](https://github.com/openebs/lvm-localpv/pull/524).
Once it does, revisit the permanent `openebs/thin-pool-size` claim. Retention
alone doesn't size a new pool. Before removing the claim, verify 95 GiB
provisioning on a fresh cluster, recovery after the last volume is deleted,
and missing-metrics alerts without the claim.
