# Design

## Context

See proposal.md (Why). Current state:

- `models/cdc/_sources.yml` tags each CDC table `cdc` through the `&cdc_table` anchor. Only
  `s3_object` also sets `meta.cdc_partition_expression` (`partition_0 || partition_1 ||
  partition_2`). It writes its `config` out in full, because a YAML merge key does not merge
  nested maps.
- `update_source_pending` (`macros/ops/queries.sql`) prunes `s3_object` with that expression. It
  reads only partitions `>=` the `YYYYMMDD` of `position` minus one day.
- `hub_s3object` and `sat_s3object_fm` repeat the same filter by hand in their incremental
  branch, next to `cdc_window`. Unit test `filemanager_reads_from_day_before_position` covers
  it.
- All three take the bound from `cdc_watermark_value`, which renders a scalar subquery on
  `ops.cdc_watermark` (a literal under `cdc_watermark_overrides` in unit tests). Decision 0003
  records that "a subquery bound defeats Spectrum partition pruning". The measurements below
  show that it does not: today's subquery bound prunes as well as a constant does.
- The Metadata, Workflow and Sequence Run Manager reads come in three shapes (see the
  [cdc-models how-to](../../../../docs/dev/cdc-models.md)):
  1. **Single-table window**: `where {{ cdc_bound(...) }}`, which is `cdc_window` when
     incremental. 15 raw vault models over 9 tables: `hub_library`, `sat_library_mm`,
     `hub_owner`, `sat_owner_mm`, `hub_project`, `sat_project_mm`, `hub_sample`,
     `hub_external_sample`, `hub_external_subject`, `sat_external_subject_mm`,
     `hub_internal_subject`, `sat_internal_subject_mm`, `hub_sequencing_run`,
     `sat_sequencing_run_detail`, `hub_workflow_run`. None of them aliases the source.
  2. **Join read when any side changes**: `cdc_upper_bound` on every side, plus `cdc_window(a) or
     cdc_window(b)`. Examples are `sat_sequencing_run_state`, `sat_workflow_run_detail` and
     `link_project_ownership`.
  3. **Current state**: the ephemeral `int_cdc_*` models (`int_cdc_state`), which read every
     row up to `pending` and flag `cdc_changed`.
- Only shape 1 can skip old partitions without changing which rows load. Shapes 2 and 3 need
  rows from before the window.
- The daily run crawls the CDC sources, then runs `dbt build`, which includes the data tests.

## Goals / Non-Goals

**Goals:**

- One implementation of the partition filter, used by the `pending` lookup and by every shape-1
  read, and declared once per source.
- Measured evidence that Spectrum prunes with the chosen form of the filter.
- No change to loaded rows, columns or load history.

**Non-Goals:**

- Pruning shape-2 joins or shape-3 current-state reads. That would need materialised current
  state, and 0003 keeps staging virtual. It can be a follow-up if the measurements show these
  reads dominate the cost.
- Changing DMS, the Glue crawler or the S3 layout. That was #54, in the infrastructure.
- Pruning on full refresh. It reads every partition up to `pending` by definition.

## Decisions

### 1. Treat every CDC source as partitioned, with Glue's column names

Every `cdc` table is read as partitioned into `partition_0`, `partition_1` and `partition_2`,
the names Glue gives DMS's `YYYY/MM/DD` folders. `cdc_partition_expression` goes, and
`s3_object` uses the `&cdc_table` anchor like every other table. A table that Glue doesn't
partition sets `config: {tags: [cdc], meta: {cdc_partitioned: false}}` and is read in full.

- One DMS endpoint setting (`date_partition_enabled`) partitions every OrcaBus table, so the
  default fits them all and the flag marks only a real exception. Unit tests, which have no
  graph to read a flag from, get the default without a separate branch.
- The names come from DMS and Glue. If the infrastructure renamed them, every read would fail
  on the missing column. A reordered date would fail `assert_cdc_partitions_valid`.
- An unpartitioned table that isn't declared is read in full by its first run, while its
  `position` is null, and then fails the next run at the start. Declaring it needs the same
  knowledge as any other way of marking it.
- Rejected: a column list on the anchor (`cdc_partition_columns`). It always held the same
  three names, and made the macro and the tests index into it.
- Rejected: an opt-in flag on the anchor. A forgotten flag would silently read every
  partition, and unit tests would need their own branch to get partitions.

### 2. Prune inside `cdc_bound`, only when incremental

`cdc_bound`'s incremental branch becomes `<partition bound> and cdc_window(...)`. A new macro,
`cdc_partition_bound(source, table)`, renders the partition bound. It renders `true` for a
source with `cdc_partitioned: false`, and when `position` is null. The columns are not qualified
with a table alias: no shape-1 read aliases its source, and a join of two partitioned tables is
shape 2.

- `cdc_bound` is only used as a standalone, conjunctive `where` on one table, which is exactly
  where Spectrum can prune. Models get pruning without being edited.
- Rejected: adding it to `cdc_window`. `cdc_window` is also used in select lists (`cdc_changed`)
  and inside `or` across join sides, where no pruning is possible. It would also force every join
  unit test fixture to carry partition columns.
- Rejected: hand-written filters per model, as `s3_object` has now. That is 17 copies, and a new
  model would easily miss it.

`hub_s3object` and `sat_s3object_fm` replace their hand-written `if is_incremental()` blocks
with `cdc_bound`. That block is `cdc_bound` with the filter written out, so the rows they load
don't change, and their unit test must still pass unchanged.

### 3. Render the partition bound as a constant

In a run, `cdc_partition_bound` reads the table's position with `run_query` when the model is
rendered. It writes the bound as a string constant, e.g. `>= '20261004'`, not as a subquery.
Under `cdc_watermark_overrides` (unit tests), it renders the same expression from the override
literal.

- A constant bound can always be matched against the partition list at plan time. The subquery
  form also prunes today (see Measurements), contrary to 0003's note, but only because Redshift
  resolves the subquery before choosing partitions. The constant doesn't depend on that
  behaviour, and the compiled SQL shows the actual date, which is easier to debug.
- It is consistent: `pending` is set in `on-run-start`, `position` moves only in `on-run-end`,
  and dbt renders each model just before it runs. The constant is therefore the value the
  subquery would return. The row filter itself, `cdc_window` on `_dms_cdc_timestamp`, stays
  exact. The partition bound only skips files.
- No new compile constraint: the constant is only in the incremental branch, and
  `is_incremental()` already needs a connection. `dbt parse`, `dbt ls` and a full-refresh compile
  render no constant.
- A missing watermark row (a new table in a personal schema, which never writes watermarks)
  reads as a null position, so `true`.
- `update_source_pending` uses the same macro for the `pending` lookup.
- Rejected: keeping the subquery (today's form). It is simpler and prunes as well (2 of 188
  partitions on `s3_object`), but pruning would rest on how Redshift plans the subquery, which
  could change without notice. If it did, reads would slow down without failing. Chosen on
  review, after task 1.1. Rejected: dates passed in by the orchestrator (0003).

### 4. Keep the one-day margin

The bound is the date of `position` minus one day, as for `s3_object` today. DMS names folders
by its own clock and time zone, not by the warehouse's cast of `_dms_cdc_timestamp`. The day
covers a commit near midnight that lands in the neighbouring folder, i.e. 0003's "two-partition
window at midnight". Pruning is safe while no row is filed more than a day before its commit
date, which the audit checks (Decision 6).

### 5. One partition-value test for every partitioned source

`assert_s3object_partitions_concatenate` becomes `assert_cdc_partitions_valid`. It loops over
the `cdc` sources not declared unpartitioned and checks each table's distinct partitions against
`^[0-9]{4}$`, `^[0-9]{2}$`, `^[0-9]{2}$`, then that they form a real date, by a round trip through
`to_date`. A null part counts as malformed. An impossible date such as `2026/00/00` sorts before
every real date of its year, so rows filed there would be skipped. It returns the source id and
the bad partition. Its cost is the same as today's test, added once for each of the smaller
tables.

### 6. Filing audit, on demand

`assert_cdc_partitions_filed` groups each partitioned table by partition. It fails on any
partition whose newest `cast(_dms_cdc_timestamp as timestamp)` date is more than one day after
the partition's date, and returns the source id, the partition, the newest commit and a row
count. It returns no business columns, so no identifiers are printed. It is gated by
`config(enabled=var('cdc_partition_audit', false))`, so it is out of the daily `dbt build`.
To run it: `dbt test -s assert_cdc_partitions_filed --vars '{"cdc_partition_audit": true}'`.

- Only a hand move or a reload can misfile rows. DMS files CDC rows by commit date. So a
  one-off run during apply, and a run after any manual move, covers the risk without a daily
  full scan of `s3_object` (the user's choice).
- Rejected: a daily check (it scans a column of every row each day), and tags (the daily run
  builds everything, and lives in another repo).

### Layers, models and downstream impact

- Layers: `cdc/` sources; `dcl/raw_vault/` through `cdc_bound`. `int_cdc_*` and the business
  vault are untouched.
- Models: `hub_s3object` and `sat_s3object_fm` (SQL edited), and the 15 shape-1 models in
  Context (rendered SQL changes, source unchanged).
- Downstream (`+`): no change in rows or columns, so `effsat_*`, the business vault and the marts
  are not affected. No mart columns change.
- Full refresh: not needed in shared or production schemas. Load history is preserved, and no
  stored table changes. `ops.cdc_watermark` keeps its columns.

## Risks / Trade-offs

- [Misfiled rows] A row filed more than a day before its commit date is skipped by an
  incremental read. It is loaded again only by a full read, and the `position` still moves past
  it. → Run the audit during apply, before merging. Document running it after any manual move of
  DMS files (`docs/dev/cdc-watermark-ops.md`).
- [Pruning doesn't take effect] Spectrum might not prune on the concatenated expression. →
  Measured in task 1.1: it prunes (see Measurements). Measure again after the change (task 6.3).
- [Small gain] Shape 2 and 3 reads still scan every partition of tables such as `app_library`
  and `sequence_run_manager_sequence`. The saving is in the `pending` lookup for every table,
  and in fewer full scans per table per run, not in removing full scans. → The measurements are
  recorded in this file, to size a follow-up.
- [Glue loses the partitions] If a re-crawl of a mixed layout drops the partition columns, every
  partitioned read fails with an unknown column. → It fails loudly rather than reading wrongly.
  Fix it with the #54 procedure.
- [DMS reload] A full reload writes `LOAD` files to the table root, which a partitioned table
  doesn't read. This is already true since #54, and not new here. → Ops doc: move them to the
  reload date's folder (not the original load date), then run the audit.
- [`pending` from pruned partitions] It is null only if no row is in a partition at or after
  the bound. That cannot happen when `position` came from the last `pending` minus the margin.
  If an operator sets `position` past every commit, the existing behaviour for a null `pending`
  applies (the position is kept), as for `s3_object` today.

## Migration Plan

1. Run the filing audit against the current sources before merging (task 5.3). Fix any
   misfiled table with the #54 procedure first.
2. Merge. The next daily run prunes. No full refresh, no watermark changes.
3. Check that the next daily run passes, and logs a `pending` for every table it reads. The run
   is the only place the pruned `pending` lookup runs, as personal targets skip it.
4. Rollback: revert the PR. Nothing stored changes, so the next run reads every partition again.

## Measurements

Task 1.1, on 2026-12-02 in the dev workgroup, before any code change. Each query counted the
rows in the current window (`cdc_window`) of one table, with one form of the partition bound.
`position` was 2026-12-01 for both tables, so the bound was `'20261130'`. Partitions, files and
times are from `SYS_EXTERNAL_QUERY_DETAIL` and `SYS_QUERY_HISTORY` (one row per query).

| Table         | Bound form                      | Rows | Partitions qualified / total | Files scanned | Query time |
|---------------|---------------------------------|-----:|-----------------------------:|--------------:|-----------:|
| `s3_object`   | (a) subquery, as today          |    2 |                      2 / 188 |            17 |      2.2 s |
| `s3_object`   | (b) constant, concatenated      |    2 |                      2 / 188 |            17 |      1.2 s |
| `s3_object`   | (c) constant, per column        |    2 |                       2 / -1 |            17 |      1.0 s |
| `s3_object`   | (d) none                        |    2 |                     94 / 188 |          1392 |     15.7 s |
| `app_library` | (a) subquery, as today          |    4 |                       2 / 63 |             3 |      1.3 s |
| `app_library` | (b) constant, concatenated      |    4 |                       2 / 63 |             3 |      1.2 s |
| `app_library` | (c) constant, per column        |    4 |                        2 / -1 |             3 |      0.9 s |
| `app_library` | (d) none                        |    4 |                      32 / 63 |            80 |      1.5 s |

- Every form returns the same rows as the unfiltered read.
- The subquery bound prunes: Spectrum resolves it before choosing partitions. Decision 0003's
  note that a subquery bound defeats pruning does not hold here, and the `s3_object` models
  already prune today.
- The concatenated and per-column forms prune the same, so the concatenated form stays. The
  per-column form reports `total_partitions` as -1, but this doesn't change what it reads.
- The gain grows with the number of files: 1392 files and 15.7 s down to 17 and about 1 s for
  `s3_object`. For the smaller Metadata Manager tables it is tens of files and a fraction of a
  second per read.

Task 1.1 chose the concatenated form. On review, the constant was kept over the subquery
(Decision 3), even though both prune.

Task 6.3, on 2026-12-03, after the change: an incremental build of the 17 changed models in a
personal schema, with the constant bound (`20261130` to `20261201`, by table). One row per model
and source read.

| Model                       | Source table                              | Partitions qualified / total | Files | Query time |
|-----------------------------|-------------------------------------------|-----------------------------:|------:|-----------:|
| `hub_s3object`              | `s3_object`                               |                      2 / 189 |    14 |      1.1 s |
| `sat_s3object_fm`           | `s3_object`                               |                      2 / 189 |    14 |      9.0 s |
| `hub_library`               | `app_library`                             |                       2 / 63 |     3 |      2.3 s |
| `hub_library`               | `sequence_run_manager_libraryassociation` |                       1 / 33 |     1 |      2.3 s |
| `sat_library_mm`            | `app_library`                             |                       2 / 63 |     3 |      1.5 s |
| `hub_sample`                | `app_sample`                              |                      2 / 189 |     3 |      1.2 s |
| `hub_external_sample`       | `app_sample`                              |                      2 / 189 |     3 |      1.4 s |
| `hub_external_subject`      | `app_subject`                             |                       2 / 34 |     2 |      1.4 s |
| `sat_external_subject_mm`   | `app_subject`                             |                       2 / 34 |     2 |      1.5 s |
| `hub_internal_subject`      | `app_individual`                          |                       2 / 33 |     2 |      1.4 s |
| `sat_internal_subject_mm`   | `app_individual`                          |                       2 / 33 |     2 |      1.3 s |
| `hub_owner`                 | `app_contact`                             |                        1 / 2 |     1 |      1.2 s |
| `sat_owner_mm`              | `app_contact`                             |                        1 / 2 |     1 |      1.3 s |
| `hub_project`               | `app_project`                             |                        1 / 6 |     1 |      1.1 s |
| `sat_project_mm`            | `app_project`                             |                        1 / 6 |     1 |      1.2 s |
| `hub_sequencing_run`        | `sequence_run_manager_sequence`           |                       1 / 62 |     1 |      1.1 s |
| `sat_sequencing_run_detail` | `sequence_run_manager_sequence`           |                       1 / 62 |     1 |      2.1 s |
| `hub_workflow_run`          | `workflow_manager_workflowrun`            |                      2 / 131 |     3 |      1.4 s |

- Every read qualifies fewer partitions than the table has: one or two days of folders.
- The build added no rows. The full refresh before it had already loaded everything up to
  `pending`, so this shows the incremental SQL runs, not that it finds new rows. Tasks 1.1 and
  3.3 show that the pruned and full reads see the same rows.
- Query time includes the merge or insert into the model, not only the source scan.
