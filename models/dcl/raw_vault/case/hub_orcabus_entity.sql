{{
    config(
        materialized='incremental',
        incremental_strategy='merge',
        unique_key='entity_hk',
        merge_update_columns=['last_seen_datetime'],
        on_schema_change='fail',
        dist='entity_hk',
        sort=['entity_hk', 'load_datetime']
    )
}}

{# ============================================================ #}
{# Business key: the orcabus_id of the entity a case refers to. #}
{# The entity lives in another OrcaBus service (library,        #}
{# workflow run, ...). Which service is resolved later in the   #}
{# business vault, so the raw vault only records that the       #}
{# reference exists.                                            #}
{# Source: CDC from the case manager link table.                #}
{# ============================================================ #}

with cm_source as (

    {# A delete row holds only the primary key, so its entity id is empty and the filter below drops it. #}
    {# The hub never loses a key because of a delete, so nothing is needed here. #}
    select distinct
        trim(external_entity_orcabus_id)    as entity_id,
        'orcabus_case_manager'              as record_source
    from {{ source('orcabus_case_manager', 'app_caseexternalentitylink') }}
    where {{ cdc_bound('orcabus_case_manager', 'app_caseexternalentitylink') }}

),

cleaned as (

    select * from cm_source
    where entity_id is not null
      and entity_id <> ''

),

transformed as (

    select
        sha2(entity_id::varchar, 256)               as entity_hk,
        entity_id,
        cast('{{ run_started_at }}' as timestamptz) as load_datetime,
        record_source,
        cast('{{ run_started_at }}' as timestamptz) as last_seen_datetime
    from cleaned

),

final as (

    select
        cast(entity_hk          as char(64))       as entity_hk,
        cast(entity_id          as char(26))       as entity_id,
        cast(load_datetime      as timestamptz)    as load_datetime,
        cast(record_source      as varchar(100))   as record_source,
        cast(last_seen_datetime as timestamptz)    as last_seen_datetime
    from transformed

)

select * from final
