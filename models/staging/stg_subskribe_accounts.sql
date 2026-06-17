with source as (

    select * from {{ source('raw', 'subskribe_accounts') }}

)

, final as (

    select
          account_id
        , company_name
        , crmid
        , currency
        , cast(created_at as date)                          as created_at

    from source

)

select * from final
