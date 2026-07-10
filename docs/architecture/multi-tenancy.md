# Multi-Tenancy & Row-Level Security

## Problem this solves

The original schema had **no tenant boundary**. There was no `owner_id`
column on any table, Row-Level Security was never enabled, and although the
API layer forwarded `owner_id` to n8n, every workflow discarded it. In
practice this meant **any signed-in user could read and modify every other
user's leads, enrichment data, and outreach** — the dashboard simply ran
`supabase.from('leads_full').select('*')` and got the entire database back.

Several code comments (e.g. in `app/api/deep-enrich/route.ts`,
*"RLS scopes this to the user's own leads automatically"*) described
protection that did not actually exist.

## The core design decision: composite key

A Google **`place_id` is globally unique per business, not per user.** The
original schema used it as the primary key of `leads`. Under multi-tenancy
that breaks: if two tenants both scrape "dentists in Austin," they collide
on the same `place_id`.

Two models were considered:

| | **A — Per-tenant copy** *(chosen)* | **B — Shared pool + ownership join** |
|---|---|---|
| `leads` key | Composite `(owner_id, place_id)` | Global `place_id`; separate `user_leads(owner_id, place_id, …)` |
| Pros | Minimal change; existing read path & `leads_full` view keep working | De-duplicates crawling across tenants (10 users → 1 crawl) |
| Cons | Same business may be crawled once per tenant | Larger refactor: every read, the view, and the UI change |

**Option A** was chosen for this iteration: it delivers real isolation with
contained blast radius. **Option B** is documented as the planned evolution
once cross-tenant crawl de-duplication becomes worth the refactor.

## What changed

### Database (`database/schema.sql`, `database/migrations/002_multi_tenancy.sql`)
- Added `owner_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE`
  to every user-owned table.
- Re-keyed `leads` to `PRIMARY KEY (owner_id, place_id)`; repointed the
  `lead_enrichment`, `lead_outreach`, and `lead_deep_enrichment` foreign keys
  and unique constraints to the composite key.
- **Enabled RLS on all eight tables** with a single `tenant_isolation` policy:
  `USING (owner_id = auth.uid()) WITH CHECK (owner_id = auth.uid())`.
- Rebuilt the `leads_full` view with `security_invoker = on` so it runs with
  the **querying user's** privileges and RLS still applies (without this, a
  view runs as its owner and silently leaks every tenant's rows).
- Fixed pre-existing **schema drift** at the same time: added the
  `leads.scrape_run_id`, `leads.notes`, `leads.is_starred` columns and the
  `lead_deep_enrichment` table that the app already referenced but v1 never
  created; added `best_outreach_status` to the view.

### Application layer (`lib/types.ts`)
- Added `owner_id` to the `Lead`, `LeadOutreach`, and `SenderProfile` types.
- **No query changes were needed for reads.** The browser already queries
  through the user's Supabase session, so once RLS is on, every existing
  `select()` is automatically scoped to `auth.uid()`. This is the payoff of
  enforcing tenancy in the database rather than the application.

## Why the service-role split matters

- **Reads / user actions** (dashboard, API routes): anon key + the user's
  JWT → RLS scopes them to `auth.uid()` automatically.
- **Background jobs** (n8n workflows): must authenticate with the
  **service-role key** (which has `BYPASSRLS`) and are *trusted* to stamp the
  correct `owner_id` (taken from the webhook payload) onto every row.

If n8n kept using the anon/publishable key, RLS would reject its inserts
because a background job carries no user JWT.

## Remaining work — n8n workflow rewiring (do against a live n8n and test)

The workflow JSON has **not** been edited on this branch, on purpose: with
RLS on, a half-wired workflow fails its inserts, and n8n can't be tested from
the repo. Each of these edits should be made in the n8n editor and verified.

**`01_mee-scraper.json`**
- Nodes *Start Scrape Run*, *Write Leads to Supabase*, *Complete Scrape Run*:
  change the `apikey` and `Authorization` header values from
  `YOUR_SUPABASE_PUBLISHABLE_KEY` → `YOUR_SUPABASE_SERVICE_ROLE_KEY`.
- *Start Scrape Run* body: add `owner_id: ($json.body && $json.body.owner_id)`.
- *Validate Input* code: carry `owner_id: body.owner_id` onto each returned item.
- *Parse & Format Results* code: add `owner_id` and `scrape_run_id` to every
  lead object it builds.

**`02_mee-enrichment.json`**
- Same key swap on all four Supabase nodes.
- *Read Leads from Supabase*: filter by `owner_id=eq.<payload owner_id>` so a
  run only enriches the caller's leads.
- *Aggregate for Supabase* / *Prepare Error Batch* code: stamp `owner_id` onto
  each enrichment row and each `lead_errors` row.
- *Write Enrichment to Supabase*: change `on_conflict=place_id` →
  `on_conflict=owner_id,place_id`.

**`04_mee-outreach.json`**
- Key swap on *Get Sender Profile*, *Get Leads*, *Upsert Outreach*.
- *Get Leads* / *Get Sender Profile*: filter by `owner_id`.
- *Parse & Build Record* code: add `owner_id` to each outreach row.
- *Upsert Outreach*: conflict target must include `owner_id`.

**`05_mee-deep-enrich.json`**
- Key swap on *Start Deep Enrich Run* and *Update Deep Enrich Row*.
- *Start Deep Enrich Run* body: add `owner_id` (the `/api/deep-enrich` route
  already looks the lead up under the user's session, so pass its `owner_id`).

## Test plan (acceptance)

1. Create **two** auth users, A and B.
2. As A: run a scrape + enrich. As B: run a different scrape + enrich.
3. Confirm A's dashboard shows only A's leads and B's only B's.
4. Direct-query `leads_full` as each user (Supabase SQL editor "run as") and
   confirm row counts match only that user's data.
5. Attempt an explicit cross-tenant read
   (`select * from leads where owner_id = '<other user>'`) → expect 0 rows.
