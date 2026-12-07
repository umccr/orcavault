# Proposal

## Why

Every CDC source table is now partitioned by DMS commit date in Glue (`partition_0/1/2` =
`YYYY/MM/DD`). The Metadata Manager, Workflow Manager and Sequence Run Manager tables were fixed in
[orcahouse-project#54](https://github.com/umccr/orcahouse-project/issues/54). OrcaVault uses those
partitions only for the filemanager's `s3_object`. Every other read of a CDC source scans every
partition since the initial load, including the run-start lookup of `pending` and daily
incremental reads that need only the last day or so of commits. This is
[orcahouse-project#55](https://github.com/umccr/orcahouse-project/issues/55), and it is the
"partition pruning on window reads" item that
[decision 0003](../../../../docs/decisions/0003-cdc-watermark-per-source-table.md) deferred.

## What Changes

- All CDC sources are treated as partitioned by date, as `s3_object` is now, so the run-start
  `pending` lookup reads only the partitions from one day before `position` onward.
- An incremental read of one CDC table's window reads only those partitions too. Today that is 15
  hubs and satellites over 9 Metadata, Sequence Run and Workflow Manager tables, plus
  `hub_s3object` and `sat_s3object_fm`. The partition filter comes from the shared bound macros,
  so a model gets it by bounding its read in the usual way. The hand-written filter in the two
  filemanager models is replaced by the shared one.
- The partition lower bound is checked to make sure Spectrum really prunes on it. Decision 0003
  records that a subquery bound defeats Spectrum partition pruning, and the current `s3_object`
  filter is such a subquery.
- The partition data test now covers every partitioned CDC source, not just `s3_object`.
- A new on-demand audit checks the date that pruning depends on: no row is filed under a
  partition more than a day before its commit date. Moving the initial-load files by hand in #54
  could have broken this. The audit reads every row, so it stays out of the daily build. It runs
  once during apply, and again after any manual move of DMS files.
- No change to which rows are loaded. Reads that need full history still scan every partition:
  current-state `int_cdc` models, lookups bounded by `pending` only, and joins that are read when
  any side changes. Full refreshes do too.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cdc-watermark`: adds requirements that incremental window reads and the `pending` lookup skip
  date partitions before the window, that full-history reads still see every partition, and that
  partition values and the filing of rows are checked (the filing on demand).

## Impact

- Sources: `models/cdc/_sources.yml` (partition metadata on every `cdc` table).
- Macros: `macros/watermark/bounds.sql` (partition bound in the incremental window read) and
  `macros/ops/queries.sql` (`pending` lookup), if the bound has to be rendered differently.
- Models: `hub_s3object` and `sat_s3object_fm` lose their hand-written filter. The other 15 models
  change only through the macro. All of them are in the raw vault, but no columns or loaded rows
  change. No full refresh is needed, and load history is kept.
- Tests: `tests/assert_s3object_partitions_concatenate.sql` is generalised to every partitioned
  source. Adds the on-demand filing audit, and new unit tests in `tests/fixtures/watermark/`.
- Docs: `docs/architecture/cdc-watermark.md`, `docs/dev/cdc-models.md`,
  `docs/dev/cdc-watermark-ops.md` (when to run the audit), and a decision record that takes up
  the pruning 0003 deferred.
- Operations: a partitioned external table reads only registered partition folders. A future
  DMS full reload that writes `LOAD` files to a table's root folder needs the #54 procedure
  again, or those rows stay invisible.
- Review: this touches raw vault models and modifies the `cdc-watermark` spec, so a maintainer
  should review it as a draft PR before apply.
