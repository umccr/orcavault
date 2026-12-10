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
{# A case and an entity it refers to.                           #}
{# The link table has OrcaBus IDs only, so the case ID is       #}
{# translated to the REDCap request_id (called request_form_id  #}
{# by the case manager) through app_case.                       #}
{# ============================================================ #}

with case_lookup as (

    {#

    The latest row of every case up to pending, not only those in the window of this run. A link in the
    window can belong to a case committed in an earlier run, and the inner join below would drop it
    otherwise. cdc_changed lets a case that arrived after its link reprocess that link.

    #}

    select
        orcabus_id,
        trim(request_form_id)   as case_id,
        cdc_changed
    from {{ ref('int_cdc_cm_case') }}

),

assoc as (

    {#

    A delete has only the primary key id, so its case and entity are copied from the previous row.
    The fill has to run over the whole history before filtering to the window.

    #}

    select
        {{ cdc_fill_delete('case_orcabus_id', 'id') }}              as case_orcabus_id,
        {{ cdc_fill_delete('external_entity_orcabus_id', 'id') }}   as entity_id,
        _dms_cdc_timestamp
    from {{ source('orcabus_case_manager', 'app_caseexternalentitylink') }}
    where {{ cdc_upper_bound('orcabus_case_manager', 'app_caseexternalentitylink') }}

),

cdc as (

    select distinct
        c.case_id,
        trim(a.entity_id)       as entity_id,
        'orcabus_case_manager'  as record_source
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
        record_source
    from cdc

),

final as (

    select
        cast({{ generate_hash_diff(['case_hk', 'entity_hk']) }}
                                    as char(64))        as case_orcabus_entity_hk,
        cast(case_hk                as char(64))        as case_hk,
        cast(entity_hk              as char(64))        as entity_hk,
        cast(load_datetime          as timestamptz)     as load_datetime,
        cast(record_source          as varchar(100))    as record_source
    from transformed
    {% if is_incremental() %}
    where not exists (
        select 1 from {{ this }} t
        where t.case_hk = transformed.case_hk
          and t.entity_hk = transformed.entity_hk
    )
    {% endif %}

)

select * from final
