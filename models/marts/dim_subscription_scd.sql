with source as (

    select * from {{ ref('stg_subskribe_subscriptions') }}

)

, versioned as (

    select
          subscription_id
        , account_id
        , subscription_state
        , start_date
        , end_date
        , cancelled_date
        , renewed_from_subscription_id
        , creation_time
        , dbt_valid_from
        , dbt_valid_to
        , row_number() over (
              partition by subscription_id
              order by dbt_valid_from
          )                                                 as version_number

    from source

)

, final as (

    select
          {{ dbt_utils.generate_surrogate_key(['subscription_id', 'dbt_valid_from']) }}
                                                            as subscription_sk
        , subscription_id
        , account_id
        , subscription_state
        , start_date
        , end_date
        , cancelled_date
        , renewed_from_subscription_id
        , creation_time

        /*
            dbt_valid_from on a 'check'-strategy snapshot reflects WHEN DBT
            FIRST OBSERVED the row, not when the underlying subscription
            actually started. On a snapshot's first-ever run, every row
            gets dbt_valid_from = that run's timestamp (e.g. "today"),
            regardless of whether the subscription itself started in 2023
            or last week.

            Fix: the earliest version (version_number = 1) uses start_date
            as its valid_from instead -- this is the subscription's real,
            business-meaningful contract start date, so this table's
            valid_from/valid_to genuinely represent "when was this row's
            data the current known truth", safely reusable by any
            consumer (not just fct_invoices, which has its own separate
            grace-window join logic for pre-billed invoices -- see
            fct_invoices.sql). Using a 1900-01-01 sentinel for ALL
            subscriptions regardless of when they actually started would
            silently break "active as of month X" queries run directly
            against this table: a subscription created last month would
            incorrectly appear to have existed since 1900. Using
            start_date avoids that, while still closing the same gap for
            fct_invoices' join (since real start_date is always before or
            equal to dbt_valid_from on first run).

            Later versions (2, 3, ...) DO have a meaningful dbt_valid_from,
            since by definition they were captured at the moment dbt
            detected an actual subscription_state change.
        */
        , case
              when version_number = 1
              then cast(start_date as timestamp)
              else dbt_valid_from
          end                                               as valid_from

        , coalesce(dbt_valid_to, cast('9999-12-31' as timestamp))
                                                            as valid_to
        , dbt_valid_to is null                              as is_current

        /*
            IMPORTANT LIMITATION, read before using subscription_state for
            any historical (non-current) month:

            subscription_state only has genuine point-in-time meaning from
            whenever dbt snapshot started running regularly onward. On the
            very first snapshot run (version_number = 1), subscription_state
            reflects whatever the CURRENT state happens to be today -- e.g.
            EXPIRED for a subscription that was renewed long ago -- even
            though that subscription was genuinely ACTIVE for its entire
            real contract life. Filtering subscription_state = 'ACTIVE' for
            a month in the past will therefore UNDERCOUNT every
            subscription that has since renewed or expired, until enough
            real snapshot history accumulates over time to capture actual
            transitions.

            For "was this subscription's contract active in month X"
            questions, use start_date / end_date / cancelled_date instead --
            these are fixed contract facts that don't change retroactively
            and are trustworthy for ANY historical month, e.g.:

                where :target_month >= start_date
                  and :target_month <  end_date
                  and (cancelled_date is null or :target_month < cancelled_date)

            This does NOT tell you whether the subscription was
            specifically ACTIVE vs PAUSED vs some other in-life state --
            only whether the contract window covers that date. For
            current-state questions ("what is this subscription's status
            right now"), subscription_state + is_current = true is fine,
            and is what active_subs_per_month in rpt_gross_revenue_monthly
            effectively replicates inline.
        */

    from versioned

)

select * from final