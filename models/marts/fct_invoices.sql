with invoices as (

    select * from {{ ref('stg_subskribe_invoices') }}

)

, subscriptions as (

    select * from {{ ref('dim_subscription_scd') }}

)

, joined as (

    select
          i.invoice_id
        , s.subscription_sk
        , i.subscription_id
        , i.account_id
        , i.invoice_date
        , i.invoice_month
        , i.total
        , i.total_nzd
        , i.currency
        , i.status

        -- accrual-basis month: the period the invoice covers,
        -- regardless of when (or whether) it was actually paid
        , i.invoice_month                                   as accrual_month

        /*
            Cash-basis month: the month status actually became PAID.

            dbt_valid_from on a 'check'-strategy snapshot reflects WHEN DBT
            FIRST OBSERVED this row, not necessarily when the status
            change happened in the real world. On the snapshot's first
            ever run (version_number = 1), dbt_valid_from is just "now" --
            the moment dbt snapshot was first executed -- for every row,
            regardless of how long ago the invoice was actually paid.

            Since the source system gives us no other "date paid" field,
            invoice_date is the best available proxy for the FIRST
            snapshot run: it assumes invoices are paid in the same month
            they're raised, which won't always be true, but is far better
            than collapsing years of paid revenue into a single month.

            Once a REAL status change is captured by a later snapshot run
            (version_number > 1), dbt_valid_from becomes a genuine,
            trustworthy timestamp of when that change was detected, and
            is used directly.
        */
        , case
              when i.status != 'PAID'
              then null
              when i.version_number = 1
              then i.invoice_month
              else date_trunc('month', cast(i.dbt_valid_from as date))
          end                                               as recognised_month

        -- revenue classification (cash-basis amounts)
        , case
              when i.status = 'PAID'
              then i.total_nzd
          end                                               as revenue_recognised
        , case
              when i.status = 'POSTED'
              then i.total_nzd
          end                                               as revenue_expected

        , i.status = 'PAID'                                 as is_revenue_recognised
        , i.status = 'POSTED'                               as is_revenue_expected
        , i.dbt_valid_from
        , i.dbt_valid_to

    from invoices                                           as i
    left join subscriptions                                 as s
        on  i.subscription_id = s.subscription_id
        -- 30-day grace window: invoices are commonly billed in advance of
        -- a subscription's earliest recorded valid_from (e.g. pro-rated
        -- or advance billing ahead of the formal subscription/renewal
        -- record being created in the source system -- observed lead
        -- time in source data tops out at 29 days). dim_subscription_scd
        -- backdates each subscription's earliest version to 1900-01-01,
        -- so this window is mainly a defensive guard once real SCD2
        -- history starts accumulating across multiple snapshot runs.
        and i.invoice_date >= s.valid_from - interval '30' day
        and i.invoice_date <  s.valid_to

)

select * from joined