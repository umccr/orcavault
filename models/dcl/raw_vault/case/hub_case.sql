{{
    config(
        materialized='incremental',
        incremental_strategy='merge',
        unique_key='case_hk',
        merge_update_columns=['last_seen_datetime'],
        on_schema_change='fail',
        dist='case_hk',
        sort=['case_hk', 'load_datetime']
    )
}}

{# ============================================================ #}
{# Business key: the REDCap request_id, which the case manager  #}
{# calls request_form_id.                                       #}
{# Sources: the REDCap PSA, and CDC from the case manager.      #}
{# Each source is read from where the last run left off,        #}
{# ie. the PSA with load_bound, CDC with cdc_bound.             #}
{# ============================================================ #}

with redcap_source as (

    select distinct
        trim(request_id)                    as case_id,
        'redcap__case'                      as record_source
    from {{ ref('redcap__case') }}
    {% if is_incremental() %}
    where {{ load_bound('load_datetime') }}
    {% endif %}

),

cm_source as (

    {# A delete row holds only the primary key, so its request_form_id is empty and the filter below drops it. #}
    {# The hub never loses a key because of a delete, so nothing is needed here. #}
    select distinct
        trim(request_form_id)               as case_id,
        'orcabus_case_manager'              as record_source
    from {{ source('orcabus_case_manager', 'app_case') }}
    where {{ cdc_bound('orcabus_case_manager', 'app_case') }}

),

cleaned as (

    select * from redcap_source
    where case_id is not null
      and case_id <> ''
    union all
    select * from cm_source
    where case_id is not null
      and case_id <> ''

),

{# ============================================================ #}
{# MERGED                                                       #}
{# One row per case_id. record_source is the highest priority   #}
{# source in the batch of this run. A key already in the hub keeps #}
{# its record_source, and the merge only moves last_seen.       #}
{# ============================================================ #}

merged as (

    select case_id, record_source
    from (
        select
            case_id,
            record_source,
            row_number() over (
                partition by case_id
                order by case record_source
                    when 'redcap__case'         then 1
                    when 'orcabus_case_manager' then 2
                    else 3
                end
            ) as rn
        from cleaned
    ) t
    where rn = 1

),

transformed as (

    select
        sha2(case_id::varchar, 256)                 as case_hk,
        case_id,
        cast('{{ run_started_at }}' as timestamptz) as load_datetime,
        record_source,
        cast('{{ run_started_at }}' as timestamptz) as last_seen_datetime
    from merged

),

final as (

    select
        cast(case_hk            as char(64))       as case_hk,
        cast(case_id            as varchar(255))   as case_id,
        cast(load_datetime      as timestamptz)    as load_datetime,
        cast(record_source      as varchar(100))   as record_source,
        cast(last_seen_datetime as timestamptz)    as last_seen_datetime
    from transformed

)

select * from final
