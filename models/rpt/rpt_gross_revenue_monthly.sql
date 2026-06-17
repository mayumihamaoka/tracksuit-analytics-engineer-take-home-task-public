with invoices as (

    select * from {{ ref('fct_invoices') }}

    -- one row per invoice: take the latest known status only, to avoid
    -- double-counting revenue across POSTED -> PAID version history
    where dbt_valid_to is null

)

, companies as (

    select * from {{ ref('dim_companies') }}

)

, subscriptions as (

    select * from {{ ref('dim_subscription_scd') }}

)

, recognised_agg as (

    /*
        Cash-basis revenue: keyed by recognised_month (the month status
        actually became PAID), NOT invoice_month. An invoice raised in
        June but paid in July contributes to July's gross_revenue here,
        avoiding retroactive restatement of June's numbers.
    */

    select
          f.recognised_month                                as month
        , c.size_grouped
        , sum(f.revenue_recognised)                         as gross_revenue
        , count(distinct f.account_id)                      as paid_companies
        , count(distinct f.subscription_id)                 as paid_subscriptions

    from invoices                                           as f
    inner join companies                                    as c
        on f.account_id = c.account_id

    where f.recognised_month is not null

    group by 1, 2

)

, expected_agg as (

    /*
        Accrual-basis "still owed" revenue: keyed by accrual_month
        (invoice_month), since this represents what was billed for that
        period and has not yet been collected.
    */

    select
          f.accrual_month                                   as month
        , c.size_grouped
        , sum(f.revenue_expected)                           as expected_revenue
        , count(distinct f.account_id)                      as billed_companies
        , count(distinct f.subscription_id)                 as billed_subscriptions

    from invoices                                           as f
    inner join companies                                    as c
        on f.account_id = c.account_id

    where f.revenue_expected is not null

    group by 1, 2

)

, combined as (

    select
          coalesce(r.month, e.month)                        as month
        , coalesce(r.size_grouped, e.size_grouped)          as size_grouped
        , coalesce(r.gross_revenue, 0)                      as gross_revenue
        , coalesce(e.expected_revenue, 0)                   as expected_revenue
        , greatest(
              coalesce(r.paid_companies, 0)
            , coalesce(e.billed_companies, 0)
          )                                                 as total_companies
        , greatest(
              coalesce(r.paid_subscriptions, 0)
            , coalesce(e.billed_subscriptions, 0)
          )                                                 as total_invoiced_subscriptions

    from recognised_agg                                     as r
    full outer join expected_agg                            as e
        on  r.month = e.month
        and r.size_grouped = e.size_grouped

)

, month_spine as (

    /*
        Explicit list of the months this report covers, independent of
        invoice activity. Needed because active_subs_per_month must count
        subscriptions that are active in a month EVEN IF no invoice was
        raised that month -- starting from the invoices table (as an
        earlier version of this CTE did) would silently exclude any
        active-but-uninvoiced subscription, which defeats the purpose of
        having a separate "active" metric at all. Generated from the same
        anchor (max invoice_date in the dataset) used for the report's
        final 12-month filter, so the spine and the rest of the report
        stay aligned.
    */

    select
        date_trunc('month', max(invoice_date)) - (interval '1' month * generate_series)
                                                            as month
    from invoices, generate_series(0, 11)

    group by generate_series

)

, active_subs_per_month as (

    /*
        Count of subscriptions whose CONTRACT was active during EACH
        month in month_spine, by size segment, using start_date /
        end_date / cancelled_date rather than subscription_state.

        Why not subscription_state: it is a point-in-time field reflecting
        ONLY the subscription's status as of today (e.g. 'EXPIRED'), with
        no historical record of what it was in an earlier month. A
        customer who renews gets a brand new subscription_id each cycle;
        by the time we look at the data, every prior-cycle subscription_id
        shows as EXPIRED even though it was genuinely active at the time
        those invoices were raised. start_date/end_date/cancelled_date are
        fixed contract facts that don't change retroactively, so they are
        the only fields here that can be trusted for historical months.

        IMPORTANT, two bugs fixed here from earlier versions of this CTE:

        1. This must NOT start from the invoices table. An earlier version
           did `from invoices inner join subscriptions`, which meant a
           subscription could only be counted as "active" if it ALSO had
           an invoice that month -- making this column redundant with
           total_invoiced_subscriptions rather than a genuinely
           independent measure of active subscriptions. Starting from
           month_spine cross joined to subscriptions fixes this: a
           subscription active with zero invoices that month is now
           correctly counted here, and will show up as a gap against
           total_invoiced_subscriptions (a legitimate, separate metric)
           rather than being silently absorbed into it.

        2. This must be segmented by size_grouped (joining companies),
           not just month. An earlier version grouped by month only,
           which silently produced a single company-wide count and
           broadcast that identical number across every segment row in
           the final output -- the same class of bug originally found
           and fixed in the GRR calculation itself.

        The 30-day-before-start_date allowance mirrors the same grace
        window used in fct_invoices, for subscriptions whose first
        invoice (and therefore presumed "real" start) lands slightly
        before the recorded start_date.
    */

    select
          m.month
        , c.size_grouped
        , count(distinct s.subscription_id)                  as total_active_subscriptions

    from month_spine                                          as m
    cross join subscriptions                                  as s
    inner join companies                                      as c
        on s.account_id = c.account_id

    where m.month >= s.start_date - interval '30' day
      and m.month <  s.end_date
      and (
            s.cancelled_date is null
            or m.month < s.cancelled_date
          )

    group by 1, 2

)

, account_month_revenue as (

    /*
        Per-account, per-month cash-basis revenue. This is the base unit
        the GRR cap needs to operate on: the cap (see grr CTE below) must
        be applied per ACCOUNT, not per invoice or per invoice-pair --
        otherwise an account with multiple invoices in the same month
        would have its cap applied invoice-by-invoice rather than against
        its true total revenue for that month, and joining on account_id
        without this pre-aggregation step would produce a cross-product
        of invoice pairs rather than a clean one-row-per-account-per-month
        comparison.
    */

    select
          account_id
        , recognised_month                                  as month
        , sum(revenue_recognised)                            as account_revenue

    from invoices

    where recognised_month is not null

    group by 1, 2

)

, grr as (

    /*
        Gross revenue retention at month M, by size segment, per
        Tracksuit's definition:

            GRR(M) = revenue at M from the cohort of customers who were
                     paying at M-12, divided by that cohort's revenue at
                     M-12, expressed as a percentage. The cohort is fixed
                     at M-12 (customers acquired after M-12 don't count).
                     Expansion is excluded: if an account pays MORE at M
                     than at M-12, their retained revenue is CAPPED at
                     the M-12 amount -- this cap is what makes the metric
                     "gross" rather than "net".

        Mechanics:
        - account_month_revenue (above) gives one row per account per
          month with their total recognised revenue that month.
        - Joining M to M-12 by account_id fixes the cohort at M-12: only
          accounts with revenue at M-12 are included (inner join), and an
          account with revenue at M but NOT at M-12 (a new customer
          acquired after M-12) correctly does not appear here at all.
        - least(current, prior) is the expansion cap: an account that
          paid more at M than at M-12 contributes only their M-12 amount
          to the numerator, not their actual (higher) M amount. An
          account that paid LESS (contraction or partial churn) still
          contributes their actual lower M amount -- the cap is one-sided,
          which is exactly what "gross, not net" means here.
        - Segmented using the company's CURRENT size_grouped from
          dim_companies (not a historical size as of M-12), applied
          consistently to both sides of the ratio. This answers: "for
          companies in segment X today, how does this cohort's revenue
          now compare to 12 months ago" -- the standard, simplest
          interpretation when size segment isn't itself tracked as
          SCD2 history.
    */

    select
          curr.month                                         as month
        , c.size_grouped
        , sum(least(curr.account_revenue, prev.account_revenue))
                                                              as cohort_revenue_current_capped
        , sum(prev.account_revenue)                          as cohort_revenue_prior_year

    from account_month_revenue                                as curr
    inner join account_month_revenue                          as prev
        on  curr.account_id = prev.account_id
        and curr.month = prev.month + interval '12' month
    inner join companies                                      as c
        on curr.account_id = c.account_id

    group by 1, 2

)

, final as (

    select
          c.month
        , c.size_grouped
        , c.total_companies
        , c.total_invoiced_subscriptions
        , coalesce(s.total_active_subscriptions, 0)         as total_active_subscriptions
        , c.gross_revenue
        , c.expected_revenue
        , round(
              100.0
              * g.cohort_revenue_current_capped
              / nullif(g.cohort_revenue_prior_year, 0)
            , 2
          )                                                 as gross_revenue_retention_pct

    from combined                                           as c
    left join active_subs_per_month                         as s
        on  c.month = s.month
        and c.size_grouped = s.size_grouped
    left join grr                                           as g
        on  c.month = g.month
        and c.size_grouped = g.size_grouped

    -- scope to the last 12 months, relative to the most recent month
    -- with any invoice activity in the dataset
    where c.month >= (
        select date_trunc('month', max(invoice_date)) - interval '11' month
        from invoices
    )

)

select * from final