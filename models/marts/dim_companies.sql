with companies as (

    select * from {{ ref('stg_hubspot_companies') }}

)

, accounts as (

    select * from {{ ref('stg_subskribe_accounts') }}

)

, joined as (

    /*
        Join condition resolves two cases:

        1. Direct match: h.company_id = a.crmid (the common case).
        2. Merged match: a.crmid appears inside h.merged_object_ids.
           HubSpot companies can be merged over time -- when that
           happens, the OLD company_id is recorded in the surviving
           company's merged_object_ids (semicolon-separated), but the
           Subskribe account's crmid may still reference that old,
           now-defunct company_id. Without this second condition, those
           accounts (and all their subscriptions/invoices) would be
           silently dropped from dim_companies and every downstream
           model that requires a company match -- this was found by
           checking why total_active_subscriptions came in lower than
           a standalone count of genuinely active subscriptions: 11 of
           the missing subscriptions belonged to accounts whose crmid
           was an old, merged-away HubSpot ID, resolvable via
           merged_object_ids. A further 2 accounts have a crmid with no
           resolution anywhere in the HubSpot data (true orphans) --
           those remain unmatched and are a genuine data quality gap,
           noted in SUBMISSION.md rather than something this join can fix.
    */

    select
          {{ dbt_utils.generate_surrogate_key(['h.company_id', 'a.account_id']) }}
                                                            as company_sk
        , h.company_id
        , a.account_id
        , h.company_name
        , h.size_grouped
        , h.industry
        , h.country
        , h.created_at
        , a.currency                                        as billing_currency

    from companies                                          as h
    inner join accounts                                     as a
        on  h.company_id = a.crmid
        or  (';' || h.merged_object_ids || ';') like ('%;' || a.crmid || ';%')

)

select * from joined