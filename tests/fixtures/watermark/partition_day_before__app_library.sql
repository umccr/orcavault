select
    library_id, orcabus_id,
    null::varchar as workflow, phenotype, null::varchar as type,
    null::varchar as assay, null::varchar as quality, 'I'::varchar as op,
    '2026'::varchar as partition_0, '10'::varchar as partition_1, partition_2,
    _dms_cdc_timestamp
from (
    select
        'L_TODAY'::varchar as library_id, 'lib_today'::varchar as orcabus_id, 'tumor'::varchar as phenotype,
        '05'::varchar as partition_2, '2026-10-05 00:30'::timestamp as _dms_cdc_timestamp
    union all select 'L_PREVIOUS_DAY',  'lib_previous_day',  'normal', '04', '2026-10-05 00:31'
    union all select 'L_TWO_DAYS_BACK', 'lib_two_days_back', 'tumor',  '03', '2026-10-05 00:32'
) libraries
