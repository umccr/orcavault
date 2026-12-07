{#-

    Test that every partition of all partitioned sources is a valid date, as this depends on the infra
    settings.

-#}

{%- set partitioned = [] -%}
{%- if execute -%}
    {%- for node in graph.sources.values() | sort(attribute='unique_id') -%}
        {%- if 'cdc' in node.tags and (node.meta or {}).get('cdc_partitioned') != false -%}
            {%- do partitioned.append({'source_id': node.source_name ~ '.' ~ node.name, 'relation': node.relation_name}) -%}
        {%- endif -%}
    {%- endfor -%}
{%- endif %}

{%- for cdc_source in partitioned %}
select distinct
    '{{ cdc_source.source_id }}' as source_id,
    partition_0 as partition_year,
    partition_1 as partition_month,
    partition_2 as partition_day
from {{ cdc_source.relation }}
where not coalesce(
    case
        when regexp_instr(partition_0, '^[0-9]{4}$') > 0
         and regexp_instr(partition_1, '^[0-9]{2}$') > 0
         and regexp_instr(partition_2, '^[0-9]{2}$') > 0
        then to_char(to_date(partition_0 || partition_1 || partition_2, 'YYYYMMDD'), 'YYYYMMDD')
             = partition_0 || partition_1 || partition_2
        else false
    end,
    false
)
union all
{%- endfor %}

select
    cast(null as varchar) as source_id,
    cast(null as varchar) as partition_year,
    cast(null as varchar) as partition_month,
    cast(null as varchar) as partition_day
where false
