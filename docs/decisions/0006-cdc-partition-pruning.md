# 6. Skip CDC date partitions before the window

- Status: Accepted
- Date: 2026-12-03

## Context

Since [orcahouse-project#54](https://github.com/umccr/orcahouse-project/issues/54), every CDC
table is partitioned by commit date (`YYYY/MM/DD`).
[orcahouse-project#55](https://github.com/umccr/orcahouse-project/issues/55) asks OrcaVault to
use this, a step [decision 0003](0003-cdc-watermark-per-source-table.md) deferred. Only a read
of one table's window can skip old partitions. Joins and current-state models need older rows.

## Decision

- Treat every `cdc` source as partitioned into Glue's `partition_0/1/2`, unless it sets
  `meta: {cdc_partitioned: false}`.
- Read only partitions from the day before `position` onward in `cdc_bound` (when incremental)
  and in the `pending` lookup. Not in `cdc_window`, which is also used in joins.
- Write the bound as a constant date. A subquery on `ops.cdc_watermark` also pruned when
  measured, but would rely on how Redshift plans it.
- Check the filing (`assert_cdc_partitions_filed`) on demand, not daily, as it reads every row.

## Consequences

- Window reads open a day or two of files, not all of them: 17 instead of 1392 for `s3_object`.
- Joins, lookups and current-state models still scan every partition.
- Moving DMS files by hand, including after a reload, needs the audit run afterwards.
- A table Glue doesn't partition must set `cdc_partitioned: false`. Otherwise its first run
  reads it in full, and the next run fails at the start.
