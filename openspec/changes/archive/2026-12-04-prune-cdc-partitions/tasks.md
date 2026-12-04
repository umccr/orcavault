# Tasks

Steps that run against the warehouse (unit tests, `dbt show`, builds, the audit) need the user's
AWS session and the tunnel (`house_nc`, then `house_up` if it's down), as described in the
workspace `CLAUDE.md`. Build only in the personal schema, which never writes `ops.cdc_watermark`.
Queries return counts, timestamps and partition values only, never business columns.

## 1. Measure the bound forms

- [x] 1.1 Run three `dbt show --inline "select count(*) ..."` queries over each of `s3_object` and `app_library`. Each query uses `cdc_window` plus one form of the partition bound: (a) today's subquery form, as in `hub_s3object`; (b) a constant `'YYYYMMDD'` against the concatenated columns; (c) a constant compared year, then month, then day. Look the queries up in `SYS_EXTERNAL_QUERY_DETAIL` (check its column names on Serverless first) and read `total_partitions`, `qualified_partitions` and `scanned_files`. Verify that all three forms return the same count, then record the numbers and the chosen form under a "Measurements" heading in `design.md`, and remove the Open Question it settles.

## 2. Partitioned sources

- [x] 2.1 In `models/cdc/_sources.yml`, switch `s3_object` to the `&cdc_table` anchor and drop `cdc_partition_expression`. Update the anchor's comment: every `cdc` table is partitioned into `partition_0/1/2`, and a table Glue doesn't partition sets `meta: {cdc_partitioned: false}` (design Decision 1). Verify that `dbt parse` succeeds, and that `dbt ls --resource-type source -s tag:cdc` lists all 23 `cdc` tables.

## 3. Partition bound in the macros

- [x] 3.1 Add `cdc_partition_bound(source_name, table_name)` to `macros/watermark/bounds.sql`, per design Decision 3 and the form chosen in 1.1:
  - In a run, it reads `position` with `run_query` and renders a constant for the position's date minus one day.
  - Under `cdc_watermark_overrides`, it renders the same comparison from the override literal.
  - It renders `true` for a source with `cdc_partitioned: false`, for a null or missing position, and outside `execute`.

  Verify that a connected `dbt compile -s sat_library_mm` shows a constant bound, and no subquery on the partition columns.
- [x] 3.2 Make `cdc_bound`'s incremental branch `cdc_partition_bound(...) and cdc_window(...)`. Leave `cdc_window` and `cdc_upper_bound` unchanged. Verify that `dbt compile -s hub_library` shows the bound on both the `app_library` and the `libraryassociation` reads, and that `dbt compile -s sat_sequencing_run_state` shows none.
- [x] 3.3 Use `cdc_partition_bound` for the `pending` lookup in `update_source_pending` (`macros/ops/queries.sql`), replacing the inline `cdc_partition_expression` filter. A personal target skips this macro, so check it directly: for every `cdc` table, compare the pruned `max(_dms_cdc_timestamp)` with the unpruned one using `dbt show --inline`. Verify that they are equal for every table.
- [x] 3.4 Add `is_incremental: true` unit tests for `sat_library_mm` in `tests/fixtures/watermark/watermark.yml`, reusing `*window`:
  - rows committed in the window under partitions 2026/10/05, 2026/10/04 and 2026/10/03. Only the first two load;
  - the same rows with a null `position`. All three load.

  Verify with `dbt test -s test_type:unit` that the new tests and every existing unit test pass, including `filemanager_reads_from_day_before_position` and the join tests, with no change to their fixtures.
- [x] 3.5 Update the comments in `bounds.sql`, and "The bound macros" in `docs/architecture/cdc-watermark.md`: `cdc_bound` skips partitions when incremental, and the bound is a constant. Verify the doc's table matches the macros.

## 4. Filemanager models on the shared bound

- [x] 4.1 Replace the hand-written `is_incremental()` partition and window block in `hub_s3object` and `sat_s3object_fm` with `cdc_bound('orcabus_filemanager', 's3_object')`, and trim the comments that described the old filter. Verify that `filemanager_reads_from_day_before_position` passes unchanged, and that a connected `dbt compile` of both models shows the constant bound.

## 5. Partition tests

- [x] 5.1 Replace `tests/assert_s3object_partitions_concatenate.sql` with `tests/assert_cdc_partitions_valid.sql`. It loops over every `cdc` source not declared unpartitioned and returns the source id and any malformed partition (design Decision 5). Verify that `dbt test -s assert_cdc_partitions_valid` passes, and that it fails when run once with a deliberately wrong pattern.
- [x] 5.2 Add `tests/assert_cdc_partitions_filed.sql`, gated by `config(enabled=var('cdc_partition_audit', false))` (design Decision 6). It returns the source id, partition, newest commit and row count for any partition holding a commit more than one day after the partition's date, and no business columns. Verify that `dbt ls -s assert_cdc_partitions_filed` lists nothing without the var, and lists the test with `--vars '{"cdc_partition_audit": true}'`.
- [x] 5.3 Run the audit: `dbt test -s assert_cdc_partitions_filed --vars '{"cdc_partition_audit": true}'`. Verify that it passes. If it fails, stop and report the failing tables and partitions (aggregates only), since they need the #54 procedure before merging.
- [x] 5.4 Document the audit in `docs/dev/cdc-watermark-ops.md`: when to run it, and the command. Run it after any manual move of DMS files, and after a DMS reload, whose `LOAD` files go into the reload date's folder. Update "Adding a source or a model" in `docs/dev/cdc-models.md` for the anchor and the `cdc_partitioned: false` opt-out. Verify the documented commands match 5.2 and 5.3.

## 6. Validate

- [x] 6.1 In the personal schema, run `dbt_status`, then `dbt_defer`. It rebuilds, with `-f`, every model whose SQL or macros changed and everything downstream of them. Verify that the build passes.
  - Result (2026-12-03): all 17 changed models and 80 selected nodes built. 11 `relationships` tests failed, and 14 marts downstream of them were skipped. Every failing row is a key that dev's parent holds under a legacy-only record source (`spreadsheet__google_lims`, `data_portal_*`, `legacy_data_portal_limsrow`). The personal full refresh ran without `load_legacy`, so the personal hubs and `link_library_sequencing_run` don't have those keys, while the legacy and spreadsheet satellites were deferred to dev. The full-refresh path doesn't use the partition bound, and the CDC keys match dev exactly (e.g. 9,658,423 in `hub_s3object`).
  - Re-run (2026-12-04), after the switch to default partitioning (design Decision 1): `dbt_defer` built every changed model, with 25 `relationships` failures of the same kind. The personal hubs lack only keys from `spreadsheet__google_lims` and `data_portal_*` record sources, and hold none that dev lacks. All 10 unit tests, `assert_cdc_partitions_valid`, `assert_cdc_sources_bounded`, `assert_cdc_positions_valid`, the 17 models run incrementally, and the filing audit passed.
- [x] 6.2 Run the 17 changed models incrementally, without `-f`: `dbt build -s hub_s3object sat_s3object_fm hub_library sat_library_mm hub_owner sat_owner_mm hub_project sat_project_mm hub_sample hub_external_sample hub_external_subject sat_external_subject_mm hub_internal_subject sat_internal_subject_mm hub_sequencing_run sat_sequencing_run_detail hub_workflow_run`. Verify that it passes and adds no rows: 6.1 already loaded everything up to `pending`, so the window holds no new rows.
- [x] 6.3 For the 6.2 queries, read `SYS_EXTERNAL_QUERY_DETAIL` as in 1.1. Verify that `qualified_partitions` is less than `total_partitions` for every source these models read, and add the numbers to "Measurements" in `design.md`.
- [x] 6.4 Run `dbt test -s assert_cdc_sources_bounded assert_cdc_positions_valid assert_cdc_partitions_valid`, and verify they pass.
- [x] 6.5 Add decision record `docs/decisions/0006-cdc-partition-pruning.md` and its index row. It covers the constant bound, pruning window reads only, the one-day margin and the on-demand filing audit. It takes up the pruning that 0003 deferred, without editing 0003. Link it from `docs/architecture/cdc-watermark.md`. Verify that the links resolve.
- [x] 6.6 Run `openspec validate prune-cdc-partitions --strict` and `make check`, and verify both pass. Check `git diff` for changes outside the files named in this list.

## Workflow follow-up

- Open a draft PR with this change folder for maintainer review before apply (raw vault models,
  `cdc-watermark` spec).
- After merge, check that the next daily run logs a `pending` for every table it reads, and
  that it passes.
- Archive with `openspec archive prune-cdc-partitions`, then fix the relative links in the
  archived `proposal.md` and `design.md`.
