{% snapshot snap_subskribe_invoices %}

{{
    config(
        target_schema = 'snapshots',
        unique_key    = 'invoice_id',
        strategy      = 'check',
        check_cols    = ['status'],
        invalidate_hard_deletes = true
    )
}}

select
      invoice_id
    , account_id
    , subscription_id
    , invoice_date
    , total
    , total_nzd
    , currency
    , status

from {{ source('raw', 'subskribe_invoices') }}

{% endsnapshot %}
