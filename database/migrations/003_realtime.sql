-- ============================================================
-- Migration 003 — enable Supabase Realtime for the dashboard
-- ============================================================
-- Adds the tables the dashboard subscribes to, to the built-in
-- `supabase_realtime` publication so INSERT/UPDATE/DELETE stream to the
-- browser. RLS still applies to Realtime, so a user only receives changes
-- to their OWN rows.
--
-- REPLICA IDENTITY FULL is set so the full row (including owner_id) is
-- present on UPDATE/DELETE events — required for RLS to evaluate the
-- tenant_isolation policy on those events.
--
-- Idempotent: safe to run more than once.
-- ============================================================

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['leads','lead_enrichment','scrape_runs','lead_outreach'] LOOP
    EXECUTE format('ALTER TABLE public.%I REPLICA IDENTITY FULL;', t);
    IF NOT EXISTS (
      SELECT 1 FROM pg_publication_tables
      WHERE pubname = 'supabase_realtime'
        AND schemaname = 'public'
        AND tablename = t
    ) THEN
      EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I;', t);
    END IF;
  END LOOP;
END $$;
