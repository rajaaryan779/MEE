# Real-time Dashboard

Leads stream into the dashboard as n8n scrapes and enriches them — no manual
refresh. Built on Supabase Realtime (Postgres logical replication over
WebSocket).

## How it works

- **Enablement (SQL):** the `leads`, `lead_enrichment`, `scrape_runs`, and
  `lead_outreach` tables are added to the `supabase_realtime` publication and
  set to `REPLICA IDENTITY FULL`. See `database/migrations/003_realtime.sql`
  (or the REALTIME section of `schema.sql` for fresh installs).
- **Client (`lib/hooks/use-realtime-reload.ts`):** a small `useRealtimeReload`
  hook subscribes to `postgres_changes` on a set of tables and calls a
  debounced `onChange`. The leads page and insights page pass their existing
  refetch function.

## Two design decisions worth noting

1. **Subscribe to tables, refetch the view.** The dashboard reads the
   `leads_full` *view*, but Realtime only publishes *tables*. So the hook
   listens on the base tables and, on any change, re-fetches `leads_full`
   rather than merging the raw row — this keeps computed columns
   (`lead_quality_score`, `best_outreach_status`) correct instead of trying to
   recompute them on the client.

2. **Debounce the burst.** A single scrape inserts ~50 leads in a few seconds.
   Without debouncing that's 50 refetches; the hook collapses the burst into
   one refetch ~700 ms after the last change.

## Tenant safety

RLS applies to Realtime. Because every table has the `tenant_isolation` policy
(`owner_id = auth.uid()`), a user only receives change events for their own
rows. `REPLICA IDENTITY FULL` ensures `owner_id` is present on UPDATE/DELETE
events so the policy can be evaluated there too.

## Verifying (needs live Supabase)

Static checks pass (typecheck + production build). To confirm end-to-end:
open the dashboard in two browsers signed in as different users, run a scrape
as one, and confirm rows appear live for that user only — the other user's
board must not change.
