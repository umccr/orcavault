# Spec Delta

## ADDED Requirements

### Requirement: CDC sources are partitioned unless declared otherwise
A `cdc`-tagged source table SHALL be treated as partitioned by DMS commit date (`YYYY/MM/DD`),
as every table of the Metadata Manager, Workflow Manager, Sequence Run Manager and filemanager
is. A table whose S3 data is not partitioned SHALL be declared unpartitioned, and SHALL then be
read in full, as before.

#### Scenario: Orcabus CDC tables are partitioned
- **WHEN** a run reads any `cdc`-tagged table of the four OrcaBus sources
- **THEN** it treats the table as partitioned by commit date

#### Scenario: Table declared unpartitioned
- **WHEN** a `cdc`-tagged table is declared unpartitioned
- **THEN** every read of it scans all of its files, and the run still succeeds

#### Scenario: Unpartitioned table not declared
- **WHEN** a `cdc`-tagged table whose S3 data is not partitioned is not declared unpartitioned
- **THEN** the first shared run reads it in full, while its `position` is null, and the next shared run fails at the start

### Requirement: The pending lookup skips partitions before the position
For a partitioned table that has a `position`, the run-start lookup of `pending` SHALL read only
the partitions dated one day before the position's date or later. With a null `position`, it
SHALL read every partition. The `pending` value SHALL be the same as a read of every partition
would give.

#### Scenario: Lookup with a position
- **WHEN** a run starts and table A has `position` = 2026-10-05 00:00
- **THEN** finding A's `pending` reads the partitions from 2026/10/04 onward, and not 2026/10/03 or earlier

#### Scenario: Lookup without a position
- **WHEN** a run starts and table A has a null `position`
- **THEN** finding A's `pending` reads every partition

### Requirement: Incremental window reads skip partitions before the window
An incremental model that reads only the window of one partitioned CDC table SHALL read only the
partitions dated one day before the table's `position` or later. It SHALL load the same rows as a
read of every partition. With a null `position`, or when the model is not incremental, it SHALL
read every partition up to `pending`.

#### Scenario: Daily incremental read
- **WHEN** an incremental hub reads table A, with `position` = 2026-10-05 00:00 and `pending` = 2026-10-05 01:00
- **THEN** it reads only the partitions from 2026/10/04 onward and loads the rows committed in the window

#### Scenario: Commit filed in the previous day's partition
- **WHEN** a row committed at 2026-10-05 00:30 is filed under 2026/10/04, and `position` = 2026-10-05 00:00
- **THEN** the incremental read loads it

#### Scenario: Full refresh
- **WHEN** a model reading table A is built for the first time or with `--full-refresh`
- **THEN** it reads every partition, up to `pending`

#### Scenario: Re-read after moving the position back
- **WHEN** an operator moves A's `position` back to 2026-09-15 00:00
- **THEN** the next shared run reads A's partitions from 2026/09/14 onward

### Requirement: Full-history reads see every partition
A read that needs rows committed before the window SHALL read every partition up to `pending`.
This covers current-state models, lookups bounded only by `pending`, and joins that are read
when any side changes.

#### Scenario: New state for an old sequence
- **WHEN** state `st_1` is committed in the window, and its sequence `seq_1` was committed in a partition months before `position`
- **THEN** the incremental read of the state still finds `seq_1`

#### Scenario: Current state of an unchanged key
- **WHEN** a link joins a changed library `L_A` to project `P_A`, whose current row is in an old partition
- **THEN** the current-state read of projects still returns `P_A`

### Requirement: Partition values are checked
The data tests SHALL fail when a partitioned CDC source has a partition whose values are not a
`YYYY/MM/DD` date.

#### Scenario: Malformed partition
- **WHEN** table A has a partition `2026/10/5`, `misc/00/00`, `2026/02/30`, or one with a null part
- **THEN** the partition test fails and names A and the partition

#### Scenario: Valid partitions
- **WHEN** every partition of every partitioned source is a `YYYY/MM/DD` date
- **THEN** the partition test passes

### Requirement: Partition filing is audited on demand
An audit SHALL fail when a partitioned CDC source holds a row whose commit date is more than one
day after its partition's date, as pruning would skip that row. The audit SHALL run only when
asked, not in a default `dbt build` or `dbt test`, because it reads every row of every source.

#### Scenario: Row filed too early
- **WHEN** the audit runs and table A has a row committed on 2026-08-01 under partition 2026/05/28, e.g. from a reload moved there by hand
- **THEN** the audit fails and names A and the partition

#### Scenario: Rows filed by commit date
- **WHEN** the audit runs and every row's commit date is on, before or one day after its partition's date
- **THEN** the audit passes

#### Scenario: Daily build
- **WHEN** the daily run runs `dbt build`
- **THEN** the audit does not run
