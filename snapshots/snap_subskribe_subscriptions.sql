{% snapshot snap_subskribe_subscriptions %}

{{
    config(
        target_schema = 'snapshots',
        unique_key    = 'subscription_id',
        strategy      = 'check',
        check_cols    = ['subscription_state'],
        invalidate_hard_deletes = true
    )
}}

select
      subscription_id
    , account_id
    , subscription_state
    , start_date
    , end_date
    , cancelled_date
    , renewed_from_subscription_id
    , creation_time
    , updated_at

from {{ source('raw', 'subskribe_subscriptions') }}

{% endsnapshot %}
