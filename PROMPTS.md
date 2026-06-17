# PROMPTS.md

The five prompts below were the ones that materially changed the model or the metric, not just wording or formatting. Each entry is what was asked, what it changed, and how the output was verified before being accepted.

---

## 1. "Invoices will change status in the same way that subscriptions will change state. But how will you refer to the changes without a snapshot?"

**What it changed:** the original `dim_subscription_scd` design used hand-rolled `LAG`/`LEAD` window functions over the raw source tables to fake an SCD2 history. This prompt pointed out that the raw source only ever exposes *current* state — there is no changelog to `LAG`/`LEAD` over in the first place. This led to introducing two dbt snapshots (`snap_subskribe_subscriptions`, `snap_subskribe_invoices`) using the `check` strategy, which is the actual mechanism for reconstructing change history from a source that only shows current state.

**How verified:** ran `dbt build` against the real CSVs and confirmed the snapshot tables populated with `dbt_valid_from`/`dbt_valid_to` columns as expected, then traced through what happens on a snapshot's first-ever run (every row's `dbt_valid_from` is the run timestamp, not anything from the source data) to find the bootstrapping edge cases this introduced.

## 2. "Wait. If one company can have multiple subscriptions after renewal, can you double check the logic in the rpt is correct?"

**What it changed:** surfaced that `total_active_subscriptions` was being computed by filtering `subscription_state = 'ACTIVE'` joined through `dim_subscription_scd`. Since each renewal creates a brand-new `subscription_id` (confirmed in the source data), a customer's *prior* subscription cycles all show as `EXPIRED` today even though they were genuinely active at the time. This led to switching that calculation to use fixed contract facts (`start_date`/`end_date`/`cancelled_date`) instead of the mutable `subscription_state` field for any historical-month question.

**How verified:** ran a standalone query for "active subscriptions as of March 2024" using the naive `subscription_state` filter versus the contract-date filter and got materially different counts (111 vs 74) on the same account history, confirming the bug was real, not theoretical.

## 3. "Can you create a diagram linking the table? 1. raw_hubspot_companies; 2. raw_subskribe_accounts; 3. raw_subskribe_invoices; 4. raw_subskribe_subscriptions * My thoughts for an initial design model: 1. dim_companies (company_name, h.company_id = a.crmid, account_id, size_grouped,industry,country, created_at); 2. dim_subscriptions (subscription_id,account_id,subscription_state,start_date,end_date,cancelled_date,renewed_from_subscription_id,creation_time, date_from, date_to, is_latest); 3. fact_subscriptions_invoiced_paid_month (month, account_id,subscription_id, total,total_nzd) WHERE status = PAID; 4. rpt_gross_revenue_monthly (month, size_grouped, total_companies, total_subs, total_gross_revenue, gross_revenue_retention - ie. revenue at month M from the cohort of customers who were paying at month M-12, divided by that cohort's revenue at month M-12, expressed as a percentage.)" / "does this `fct_invoiced_paid_month` make sense? is it what is usually done in the market?"

**What it changed:** this is where the model moved away from a single invoice-status-filtered fact table toward separating accrual revenue (what was billed) from cash revenue (what was actually paid), and toward a proper dim/fact separation with an SCD2 subscription dimension instead of folding subscription state directly into the fact. The follow-up question about market convention led to recommending the now-standard `revenue_recognised` / `revenue_expected` split based on invoice status, computed in `fct_invoices`.

**How verified:** cross-checked the proposed structure against standard SaaS dimensional modelling patterns (Kimball-style dim/fact separation, cash vs. accrual revenue) before committing to it, then validated the resulting schema compiled and ran against the real data.

## 4. "Before writing SQL logic, help with the design of those tables and relationships... Add the required modelling to support the SCD2 and how that feeds into the total_subscription (STATE = ACTIVE)."

**What it changed:** this is the prompt that established the dim/fact architecture itself (`dim_companies`, `dim_subscription_scd` with `valid_from`/`valid_to`/`is_current`, `fct_invoices`) before any SQL was written — getting the ERD agreed first meant later fixes (snapshots, contract-date joins, the merged-company-ID fix) were patches to a stable structure rather than re-architecture.

**How verified:** reviewed the ERD for the join keys and cardinality before generating SQL, specifically checking that `dim_subscription_scd`'s surrogate key and valid-time columns would support the "subscriptions as of any given month" requirement from the brief, not just a current-state snapshot.

## 5. "Does this means that one company has multiple active subscription, but is only being charged/invoiced for one? if so, the total_active_subscription was right before and it is a data quality issue, not a bug"

**What it changed:** this prompt directly challenged a fix that had just been shipped, and the challenge was right to investigate even though the specific hypothesis turned out not to match the data. Checking it properly surfaced two real, separate issues: `total_active_subscriptions` had been built starting from the `invoices` table (making it impossible for an active-but-uninvoiced subscription to ever be counted), and — once that was fixed — `dim_companies`'s join was silently dropping 13 Subskribe accounts (10.7% of all accounts) whose `crmid` didn't directly match a HubSpot `company_id`, 11 of which were resolvable via `merged_object_ids`.

**How verified:** ran a standalone count of genuinely active subscriptions directly against `dim_subscription_scd` (114) and compared it to what the report produced (103, then 112 after each fix), tracing the exact gap to specific orphaned accounts rather than accepting a plausible-sounding explanation without checking the data directly.

---

**Note on AI usage generally:** most of the value here came from treating the model's first answer as a draft to pressure-test, not a final answer — several of the bugs above were only found because a follow-up question asked "are you sure" or "did you check the other file too," and the right response each time was to actually re-run the query against the real data rather than reason about it in the abstract.