{{
    config(
        materialized='incremental',
        incremental_strategy='append',
        on_schema_change='fail',
        dist='case_orcabus_entity_hk',
        sort=['case_orcabus_entity_hk', 'load_datetime']
    )
}}

{# ============================================================ #}
{# Attributes and history of the case to entity link, from the  #}
{# case manager. A delete arrives with op equal to D and is    #}
{# kept here. The effectivity satellite in the business vault  #}
{# closes the link from it.                                     #}
{# ============================================================ #}

with case_lookup as (

    {# Same lookup as link_case_orcabus_entity: every case up to pending, with cdc_changed to reprocess late cases. #}
    select
        orcabus_id,
        trim(request_form_id)   as case_id,
        cdc_changed
    from {{ ref('int_cdc_cm_case') }}

),

assoc as (

    {# Fill the case and entity of a delete from the previous row, over the whole history (see link_case_orcabus_entity). #}
    select
        id,
        "timestamp"                                                 as source_timestamp,
        op,
        _dms_cdc_timestamp,
        {{ cdc_fill_delete('case_orcabus_id', 'id') }}              as case_orcabus_id,
        {{ cdc_fill_delete('external_entity_orcabus_id', 'id') }}   as entity_id
    from {{ source('orcabus_case_manager', 'app_caseexternalentitylink') }}
    where {{ cdc_upper_bound('orcabus_case_manager', 'app_caseexternalentitylink') }}

),

cdc as (

    select
        c.case_id,
        trim(a.entity_id)       as entity_id,
        a.id,
        a.source_timestamp,
        a.op,
        a._dms_cdc_timestamp
    from assoc a
        join case_lookup c on c.orcabus_id = a.case_orcabus_id
    where c.case_id is not null
      and c.case_id <> ''
      and a.entity_id is not null
      and trim(a.entity_id) <> ''
    {% if is_incremental() %}
      and (
        {{ cdc_window('orcabus_case_manager', 'app_caseexternalentitylink', 'a._dms_cdc_timestamp') }}
        or c.cdc_changed
      )
    {% endif %}

),

transformed as (

    select
        sha2(case_id::varchar, 256)                 as case_hk,
        sha2(entity_id::varchar, 256)               as entity_hk,
        cast('{{ run_started_at }}' as timestamptz) as load_datetime,
        'app_caseexternalentitylink'                as record_source,
        {{ generate_hash_diff([
            'id',
            'source_timestamp',
            'op',
            '_dms_cdc_timestamp'
        ]) }}                                       as hash_diff,
        id,
        source_timestamp,
        op,
        _dms_cdc_timestamp
    from cdc

),

final as (

    select
        cast({{ generate_hash_diff(['case_hk', 'entity_hk']) }}
                                        as char(64))     as case_orcabus_entity_hk,
        cast(load_datetime              as timestamptz)  as load_datetime,
        cast(record_source              as varchar(100)) as record_source,
        cast(hash_diff                  as char(64))     as hash_diff,
        cast(id                         as bigint)       as id,
        cast(source_timestamp           as timestamptz)  as source_timestamp,
        cast(op                         as char(1))      as op,
        cast(_dms_cdc_timestamp         as timestamptz)  as _dms_cdc_timestamp
    from transformed
    {% if is_incremental() %}
    where not exists (
        select 1 from {{ this }} t
        where t.hash_diff = transformed.hash_diff
    )
    {% endif %}

)

select * from final
