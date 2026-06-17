with source as (

    select * from {{ ref('snap_subskribe_invoices') }}

)

, final as (

    select
          invoice_id
        , account_id
        , subscription_id
        , cast(invoice_date as date)                        as invoice_date
        , date_trunc('month', cast(invoice_date as date))   as invoice_month
        , cast(total as decimal(18, 2))                     as total
        , cast(total_nzd as decimal(18, 2))                 as total_nzd
        , currency
        , status
        , dbt_valid_from
        , dbt_valid_to
        , row_number() over (
              partition by invoice_id
              order by dbt_valid_from
          )                                                 as version_number

    from source

)

select * from final