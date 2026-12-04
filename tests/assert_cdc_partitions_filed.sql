{#-

    Asserts that all CDC rows using a date partition are not more than one day before the commit
    date. This test is off by default because it reads every row of all partitioned sources.

-#}

{{ config(enabled=var('cdc_partition_audit', false)) }}

{%- set partitioned = [] -%}
{%- if execute -%}
    {%- for node in graph.sources.values() | sort(attribute='unique_id') -%}
        {%- if 'cdc' in node.tags and (node.meta or {}).get('cdc_partitioned') != false -%}
            {%- do partitioned.append({'source_id': node.source_name ~ '.' ~ node.name, 'relation': node.relation_name}) -%}
        {%- endif -%}
    {%- endfor -%}
{%- endif %}

with partitions as (
{%- for cdc_source in partitioned %}
    select
        '{{ cdc_source.source_id }}' as source_id,
        partition_0 || partition_1 || partition_2 as partition_date,
        max(cast(_dms_cdc_timestamp as timestamp)) as newest_commit,
        count(*) as row_count
    from {{ cdc_source.relation }}
    group by 1, 2
    union all
{%- endfor %}
    select
        cast(null as varchar) as source_id,
        cast(null as varchar) as partition_date,
        cast(null as timestamp) as newest_commit,
        cast(null as bigint) as row_count
    where false
)

{#- Malformed partitions are left to `assert_cdc_partitions_valid`. #}
select source_id, partition_date, newest_commit, row_count
from partitions
where regexp_instr(partition_date, '^[0-9]{8}$') > 0
  and to_char(newest_commit, 'YYYYMMDD')
      > to_char(dateadd(day, 1, to_date(partition_date, 'YYYYMMDD')), 'YYYYMMDD')
