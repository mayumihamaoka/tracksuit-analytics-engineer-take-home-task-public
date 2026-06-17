# Submission

## How to run the project

1. Install dependencies and load raw data per `SETUP.md`.
2. Install the `dbt_utils` package:
   ```
   dbt deps
   ```
3. Run snapshots, models, and tests:
   ```
   dbt build
   ```

This runs `snap_subskribe_subscriptions` and `snap_subskribe_invoices` first, then the staging models, then `dim_companies`, `dim_subscription_scd`, `fct_invoices`, and finally `rpt_gross_revenue_monthly`, followed by all schema tests.

**Note on snapshots:** this project uses dbt snapshots to reconstruct change history for `subscription_state` and invoice `status`, since the raw source tables only expose current state, not a changelog. On the very first `dbt snapshot` run, every row is necessarily a "first observation," so there is no real history yet to distinguish a genuine state change from the snapshot simply seeing the row for the first time. Two places in the model account for this explicitly (see Data Quality Issues below). In a real production setting, the snapshot job would run on a schedule (e.g. daily) so that real history accumulates over time and these compromises become unnecessary.

## Architecture

```
sources (raw)
  -> snapshots (snap_subskribe_subscriptions, snap_subskribe_invoices)
  -> staging (stg_hubspot_companies, stg_subskribe_accounts,
              stg_subskribe_subscriptions, stg_subskribe_invoices)
  -> marts
       dim_companies            -- company + billing account dimension
       dim_subscription_scd     -- SCD2 dimension, one row per subscription_state version
       fct_invoices              -- one row per invoice version, revenue split into recognised/expected
  -> rpt
       rpt_gross_revenue_monthly -- monthly GRR by size segment, last 12 months
```

`dim_companies` and `dim_subscription_scd` are designed as general-purpose, reusable building blocks, not single-purpose tables for this report: `dim_subscription_scd` answers "what was this subscription's state as of any month" for any future use case (forecasting, churn analysis, cohort work), not just GRR, and `dim_companies` is the canonical company-to-account bridge any team could join against.

## Key assumptions

- **Size segment is the company's current segment, not a historical one.** `size_grouped` is not tracked with SCD2 history, so GRR for month M-12 uses the same current `size_grouped` as month M. This answers "for companies in segment X today, how has this cohort's revenue changed" rather than "what segment was this company in 12 months ago." If `size_grouped` changes meaningfully over time, this is the simplest defensible interpretation given what's modelled.
- **Revenue is recognised on a cash basis (`status = PAID`), not accrual.** `revenue_recognised` and the GRR calculation are both based on when an invoice was actually paid (`recognised_month`), not the month it was billed (`accrual_month`/`invoice_month`). This avoids retroactively restating a month's revenue every time an old invoice gets paid late, which an accrual-month-keyed cap would otherwise do.
- **GRR cohort matching is done at the account level, not the subscription level.** A customer who renews gets a brand-new `subscription_id` each cycle (confirmed in the source data — every renewal creates a new ID rather than reusing the old one). Matching the GRR cohort on `account_id` instead correctly treats a renewed customer as the same retained customer.
- **A 30-day grace window is applied when joining invoices to subscriptions on date range.** Source data shows invoices are sometimes billed up to 29 days before a subscription's recorded `start_date` (e.g. pro-rated or advance billing ahead of the formal subscription record). Without this window, those invoices would fail to match any subscription.
- **VOIDED invoices are retained, not filtered out, in the fact table.** They contribute null/zero to both `revenue_recognised` and `revenue_expected`, so they net out automatically in aggregations without needing a `WHERE` filter anywhere downstream — this keeps the full invoice version history intact.

## Metric definition calls

Tracksuit's stated definition is:

> GRR(M) = revenue at month M from the cohort of customers paying at M-12, divided by that cohort's revenue at M-12, as a percentage. Cohort fixed at M-12. Expansion is excluded via a cap at the M-12 amount.

Implementation decisions:

- **The expansion cap is applied per account, not per invoice.** Revenue is first aggregated to one row per account per month (`account_month_revenue`), then `least(current_month_revenue, prior_year_revenue)` is applied at that level. Applying the cap per invoice instead would be wrong if an account has multiple invoices in the same month — the cap needs to operate on the account's total revenue for the month, not invoice-by-invoice.
- **The cohort join is an inner join on `account_id` between `account_month_revenue` at M and M-12.** This naturally satisfies "cohort fixed at M-12": an account with revenue at M but not at M-12 (a new customer) is correctly excluded from the numerator and denominator entirely, since there's no M-12 row to join to.
- **GRR is computed per size segment**, joining the capped cohort revenue to `dim_companies` and grouping by `size_grouped` in addition to month. An earlier version of this calculation grouped by month only and silently broadcast one company-wide percentage across every segment row — worth flagging as the kind of mistake that's easy to make and easy to miss, since the query still runs and returns plausible-looking numbers.
- **`total_active_subscriptions` counts subscriptions whose contract was active in a month, independent of whether they were invoiced that month.** An earlier version of this calculation started from the invoices table, which meant a subscription could only be counted as "active" if it also had an invoice that month — making it redundant with the invoiced-subscriptions count rather than a genuinely independent metric. It now uses an explicit month spine crossed with the subscription dimension, filtered on `start_date`/`end_date`/`cancelled_date`.
- **The report is scoped to the last 12 months of activity in the dataset**, anchored to the most recent invoice date, per the brief.

## Data quality issues found and how they were handled

- **Subscription state and invoice status have no historical record in the source — only current state.** Both `subscription_state` and invoice `status` are snapshotted (`snap_subskribe_subscriptions`, `snap_subskribe_invoices`) to reconstruct change history going forward. On the snapshot's first run, every row is a "first observation," so `dbt_valid_from` reflects when the snapshot first saw the row, not necessarily when the subscription or invoice genuinely entered that state. Two compromises follow from this: `dim_subscription_scd`'s earliest version of each subscription uses the real `start_date` as `valid_from` rather than the snapshot's run timestamp (otherwise every subscription would appear to exist "since the snapshot first ran," breaking any historical point-in-time query). `fct_invoices`'s `recognised_month` falls back to `invoice_month` for an invoice's first-observed version, rather than the snapshot's run timestamp, since there's no real "date paid" field in the source to recover the true historical payment date. Both compromises stop being necessary once the snapshot has run long enough to capture genuine transitions.
- **Some invoices are billed before a subscription's recorded `start_date` (up to 29 days in the observed data).** This looks like deliberate pro-rated or advance billing, not a data error. Handled with a 30-day grace window on date-range joins between invoices and subscriptions, rather than excluding these invoices.
- **13 of 122 Subskribe accounts (10.7%) have a `crmid` that does not directly match any HubSpot `company_id`.** 11 of these are resolvable: the `crmid` is an old HubSpot company ID that was later merged into a surviving record, recorded in that record's `merged_object_ids` field. `dim_companies`'s join was extended to check both a direct match and a match inside `merged_object_ids`. The remaining 2 accounts have a `crmid` with no resolution anywhere in the HubSpot data — a genuine, unresolvable gap. These 2 accounts (and their subscriptions/invoices) are excluded from every segment-level report, since `size_grouped` can't be determined for them. This was caught by a sanity check comparing `total_active_subscriptions` against a standalone count of genuinely active subscriptions in the dimension table directly — the report's number came in lower than expected, which led to tracing the gap back to the join.
- **Invoice cadence is monthly and clean** (median ~30 day gap between consecutive invoices on the same subscription), so no spreading/proration logic was needed to normalise invoice amounts to a monthly figure.

## What I'd do differently in production

- Run `dbt snapshot` on a schedule from day one, so the bootstrapping compromises noted above become unnecessary almost immediately rather than persisting indefinitely.
- Track `size_grouped` with its own SCD2 history if segment-over-time analysis becomes a real requirement, rather than always using the company's current segment.
- Add a `dbt_utils.accepted_range` or similar test asserting `total_invoiced_subscriptions <= total_active_subscriptions` for every row, to catch a regression of the bug described above automatically rather than relying on manual spot-checks.
- Investigate the 2 unresolvable `crmid` values with the data/CRM team rather than just excluding them — this took a few minutes to trace and would take a CRM admin seconds to resolve at the source.