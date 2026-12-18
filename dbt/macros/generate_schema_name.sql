-- Use the folder schema (staging, marts) as-is instead of dbt's default "dbt_staging".
{% macro generate_schema_name(custom_schema_name, node) -%}
    {{ custom_schema_name if custom_schema_name else target.schema }}
{%- endmacro %}
