-- ============================================================
-- Migration 002 — Single-tenant  →  Multi-tenant + RLS
-- ============================================================
-- Purpose: upgrade a database that was created with the ORIGINAL
-- (v1) schema.sql — which had no owner_id and no Row-Level Security,
-- meaning every signed-in user could read every other user's leads.
--
-- After this migration:
--   • every user-owned table has a NOT NULL owner_id → auth.users(id)
--   • `leads` is keyed on (owner_id, place_id) so two tenants can each
--     own a copy of the same Google business
--   • RLS is enabled everywhere; a user can only see/write their own rows
--   • the missing v1 columns/tables the app already referenced are added
--
-- ⚠️  BEFORE YOU RUN THIS
--   1. Take a backup (Supabase → Database → Backups, or pg_dump).
--   2. Set the placeholder below to the auth user UUID that should own
--      all pre-existing rows (find it in Supabase → Authentication →
--      Users). On a fresh/empty database the backfills are no-ops and
--      the placeholder is irrelevant.
--   3. Run the whole file in one transaction (the SQL editor does this).
-- ============================================================

BEGIN;

-- Pick the owner for all existing rows. Replace the UUID below.
-- (Used only to backfill rows that existed before multi-tenancy.)
DO $$
DECLARE
  v_default_owner CONSTANT UUID := '00000000-0000-0000-0000-000000000000'; -- <<< REPLACE ME
BEGIN
  -- Stash it so the statements below can read it via a temp GUC.
  PERFORM set_config('app.default_owner', v_default_owner::text, true);
END $$;

-- ------------------------------------------------------------
-- 1. Add owner_id columns (nullable for now so we can backfill)
-- ------------------------------------------------------------
ALTER TABLE leads                ADD COLUMN IF NOT EXISTS owner_id UUID;
ALTER TABLE lead_enrichment      ADD COLUMN IF NOT EXISTS owner_id UUID;
ALTER TABLE lead_errors          ADD COLUMN IF NOT EXISTS owner_id UUID;
ALTER TABLE scrape_runs          ADD COLUMN IF NOT EXISTS owner_id UUID;
ALTER TABLE enrichment_runs      ADD COLUMN IF NOT EXISTS owner_id UUID;
ALTER TABLE sender_profiles      ADD COLUMN IF NOT EXISTS owner_id UUID;
ALTER TABLE lead_outreach        ADD COLUMN IF NOT EXISTS owner_id UUID;

-- ------------------------------------------------------------
-- 2. Backfill owner_id
--    • child rows inherit from their parent lead (place_id was unique
--      in v1, so this join is unambiguous)
--    • parentless rows (runs, errors, profiles) get the default owner
-- ------------------------------------------------------------
UPDATE leads
   SET owner_id = current_setting('app.default_owner')::uuid
 WHERE owner_id IS NULL;

UPDATE lead_enrichment e
   SET owner_id = l.owner_id
  FROM leads l
 WHERE e.place_id = l.place_id AND e.owner_id IS NULL;

UPDATE lead_outreach o
   SET owner_id = l.owner_id
  FROM leads l
 WHERE o.place_id = l.place_id AND o.owner_id IS NULL;

UPDATE lead_errors     SET owner_id = current_setting('app.default_owner')::uuid WHERE owner_id IS NULL;
UPDATE scrape_runs     SET owner_id = current_setting('app.default_owner')::uuid WHERE owner_id IS NULL;
UPDATE enrichment_runs SET owner_id = current_setting('app.default_owner')::uuid WHERE owner_id IS NULL;
UPDATE sender_profiles SET owner_id = current_setting('app.default_owner')::uuid WHERE owner_id IS NULL;
-- Any enrichment/outreach whose parent lead was already gone:
UPDATE lead_enrichment SET owner_id = current_setting('app.default_owner')::uuid WHERE owner_id IS NULL;
UPDATE lead_outreach   SET owner_id = current_setting('app.default_owner')::uuid WHERE owner_id IS NULL;

-- ------------------------------------------------------------
-- 3. Add the FK to auth.users + enforce NOT NULL
-- ------------------------------------------------------------
DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'leads','lead_enrichment','lead_errors','scrape_runs',
    'enrichment_runs','sender_profiles','lead_outreach'
  ]
  LOOP
    EXECUTE format('ALTER TABLE %I ALTER COLUMN owner_id SET NOT NULL;', t);
    EXECUTE format(
      'ALTER TABLE %I DROP CONSTRAINT IF EXISTS %I;', t, t || '_owner_fk');
    EXECUTE format(
      'ALTER TABLE %I ADD CONSTRAINT %I '
      || 'FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE;',
      t, t || '_owner_fk');
  END LOOP;
END $$;

-- ------------------------------------------------------------
-- 4. Rework the primary/foreign keys for composite tenancy
--    leads:  PK place_id  →  PK (owner_id, place_id)
-- ------------------------------------------------------------
-- Drop child FKs that point at leads(place_id) before we drop that key.
ALTER TABLE lead_enrichment DROP CONSTRAINT IF EXISTS lead_enrichment_place_id_fkey;
ALTER TABLE lead_outreach   DROP CONSTRAINT IF EXISTS lead_outreach_place_id_fkey;
ALTER TABLE lead_errors     DROP CONSTRAINT IF EXISTS lead_errors_place_id_fkey;

-- Swap the leads primary key.
ALTER TABLE leads DROP CONSTRAINT IF EXISTS leads_pkey;
ALTER TABLE leads ADD  CONSTRAINT leads_pkey PRIMARY KEY (owner_id, place_id);

-- lead_enrichment: unique(place_id) → unique(owner_id, place_id) + composite FK
ALTER TABLE lead_enrichment DROP CONSTRAINT IF EXISTS lead_enrichment_place_id_key;
ALTER TABLE lead_enrichment DROP CONSTRAINT IF EXISTS lead_enrichment_owner_place_unique;
ALTER TABLE lead_enrichment ADD  CONSTRAINT lead_enrichment_owner_place_unique UNIQUE (owner_id, place_id);
ALTER TABLE lead_enrichment ADD  CONSTRAINT lead_enrichment_lead_fk
  FOREIGN KEY (owner_id, place_id) REFERENCES leads(owner_id, place_id) ON DELETE CASCADE;

-- lead_outreach: unique(place_id,profile_id,channel) → prefix owner_id + composite FK
ALTER TABLE lead_outreach DROP CONSTRAINT IF EXISTS lead_outreach_unique;
ALTER TABLE lead_outreach ADD  CONSTRAINT lead_outreach_unique UNIQUE (owner_id, place_id, profile_id, channel);
ALTER TABLE lead_outreach ADD  CONSTRAINT lead_outreach_lead_fk
  FOREIGN KEY (owner_id, place_id) REFERENCES leads(owner_id, place_id) ON DELETE CASCADE;

-- lead_errors stays a soft log (place_id kept, no hard FK).

-- ------------------------------------------------------------
-- 5. Add the columns the app referenced but v1 never created
-- ------------------------------------------------------------
ALTER TABLE leads ADD COLUMN IF NOT EXISTS scrape_run_id UUID REFERENCES scrape_runs(id) ON DELETE SET NULL;
ALTER TABLE leads ADD COLUMN IF NOT EXISTS notes         TEXT;
ALTER TABLE leads ADD COLUMN IF NOT EXISTS is_starred    BOOLEAN DEFAULT FALSE;

-- ------------------------------------------------------------
-- 6. Create lead_deep_enrichment (used by /api/deep-enrich + workflow 05)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS lead_deep_enrichment (
  id                       UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  owner_id                 UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  place_id                 TEXT NOT NULL,
  status                   TEXT DEFAULT 'running',
  triggered_by             TEXT,
  pages_visited            JSONB,
  page_selection_rationale TEXT,
  personal_contacts        JSONB,
  generic_contacts         JSONB,
  social_profiles          JSONB,
  confidence               NUMERIC(3,2),
  llm_notes                TEXT,
  has_personal_email       BOOLEAN DEFAULT FALSE,
  has_personal_phone       BOOLEAN DEFAULT FALSE,
  has_owner_name           BOOLEAN DEFAULT FALSE,
  personal_contact_count   INTEGER DEFAULT 0,
  model_used               TEXT,
  tokens_input             INTEGER,
  tokens_output            INTEGER,
  error_message            TEXT,
  duration_ms              INTEGER,
  created_at               TIMESTAMPTZ DEFAULT NOW(),
  completed_at             TIMESTAMPTZ,
  CONSTRAINT lead_deep_enrichment_lead_fk
    FOREIGN KEY (owner_id, place_id) REFERENCES leads(owner_id, place_id) ON DELETE CASCADE
);

-- ------------------------------------------------------------
-- 7. Indexes (owner_id-first)
-- ------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_leads_owner                ON leads(owner_id);
CREATE INDEX IF NOT EXISTS idx_leads_owner_scraped_at     ON leads(owner_id, scraped_at DESC);
CREATE INDEX IF NOT EXISTS idx_leads_scrape_run           ON leads(scrape_run_id);
CREATE INDEX IF NOT EXISTS idx_enrichment_owner_place     ON lead_enrichment(owner_id, place_id);
CREATE INDEX IF NOT EXISTS idx_sender_profiles_owner      ON sender_profiles(owner_id);
CREATE INDEX IF NOT EXISTS idx_lead_outreach_owner_place  ON lead_outreach(owner_id, place_id);
CREATE INDEX IF NOT EXISTS idx_deep_enrich_created        ON lead_deep_enrichment(owner_id, place_id, created_at DESC);
CREATE UNIQUE INDEX IF NOT EXISTS idx_sender_profiles_one_default
  ON sender_profiles(owner_id) WHERE is_default;

-- ------------------------------------------------------------
-- 8. Enable RLS + tenant-isolation policy on every table
-- ------------------------------------------------------------
DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'leads','lead_enrichment','lead_errors','scrape_runs',
    'enrichment_runs','sender_profiles','lead_outreach','lead_deep_enrichment'
  ]
  LOOP
    EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY;', t);
    EXECUTE format('DROP POLICY IF EXISTS tenant_isolation ON %I;', t);
    EXECUTE format(
      'CREATE POLICY tenant_isolation ON %I FOR ALL TO authenticated '
      || 'USING (owner_id = auth.uid()) WITH CHECK (owner_id = auth.uid());', t);
  END LOOP;
END $$;

-- ------------------------------------------------------------
-- 9. Rebuild leads_full with security_invoker + the new columns
--    (run the VIEW section of schema.sql, reproduced here)
-- ------------------------------------------------------------
DROP VIEW IF EXISTS leads_full;
CREATE VIEW leads_full
WITH (security_invoker = on) AS
SELECT
  l.*,
  e.email, e.all_emails_found, e.website_phone, e.all_phones_found, e.owner_name,
  e.linkedin_profiles, e.linkedin, e.facebook, e.instagram, e.twitter, e.youtube, e.tiktok,
  e.company_description, e.email_valid, e.crawl_status, e.sitemap_used, e.pages_crawled, e.enriched_at,
  lo.best_personalization_score,
  lo.best_outreach_status,
  compute_lead_quality_score(
    l.website, l.google_rating, l.review_count, l.maps_description,
    l.opening_hours, e.email, e.email_valid, e.website_phone,
    e.owner_name, e.company_description, e.crawl_status,
    e.pages_crawled, e.sitemap_used, e.linkedin_profiles,
    lo.best_personalization_score
  ) AS lead_quality_score
FROM leads l
LEFT JOIN lead_enrichment e
  ON e.owner_id = l.owner_id AND e.place_id = l.place_id
LEFT JOIN (
  SELECT
    owner_id, place_id,
    MAX(personalization_score) FILTER (WHERE model_used IS NOT NULL AND model_used != 'failed') AS best_personalization_score,
    (ARRAY['draft','sent','replied'])[
      MAX(CASE status WHEN 'replied' THEN 3 WHEN 'sent' THEN 2 WHEN 'draft' THEN 1 ELSE 0 END)
    ] AS best_outreach_status
  FROM lead_outreach
  GROUP BY owner_id, place_id
) lo ON lo.owner_id = l.owner_id AND lo.place_id = l.place_id;

GRANT SELECT ON leads_full TO authenticated;

COMMIT;

-- ============================================================
-- POST-MIGRATION CHECKLIST (do these after the SQL succeeds)
--   □ Update the n8n workflows to (a) authenticate with the SERVICE-ROLE
--     key instead of the anon/publishable key, and (b) stamp owner_id
--     (from the webhook payload) onto every inserted row, and change the
--     upsert conflict targets to (owner_id, place_id[, ...]).
--   □ Re-test scrape → enrich → outreach end to end as two different
--     users and confirm neither can see the other's leads.
-- ============================================================
