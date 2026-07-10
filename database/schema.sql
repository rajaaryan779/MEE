-- ============================================================
-- Growth Engine — Supabase Schema (v2, multi-tenant)
-- ============================================================
-- Run this in your Supabase SQL editor on a FRESH project before
-- importing the n8n workflows.
--
-- If you already deployed the single-tenant v1 schema, do NOT run
-- this file — run database/migrations/002_multi_tenancy.sql instead,
-- which upgrades an existing database in place.
--
-- ── What "multi-tenant" means here ──────────────────────────
-- Every row of user data carries an owner_id (the Supabase auth user
-- who created it). Row-Level Security (RLS) is enabled on every table
-- so Postgres itself guarantees a signed-in user can only ever read or
-- write their OWN rows — even if the application layer has a bug.
--
-- ── Key-design note (important) ─────────────────────────────
-- A Google `place_id` is globally unique per BUSINESS, not per user.
-- If two tenants scrape the same business they would collide on a
-- single-column `place_id` primary key. So `leads` is keyed on the
-- COMPOSITE (owner_id, place_id): each tenant owns their own copy of a
-- business, and all child tables reference that composite key.
--
-- ── Who writes with which key ───────────────────────────────
-- • The dashboard / API routes read & write with the user's JWT
--   (anon key + session) → RLS scopes them automatically to auth.uid().
-- • The n8n workflows write with the SERVICE-ROLE key (which bypasses
--   RLS) and must stamp owner_id on every row from the webhook payload.
-- ============================================================


-- ============================================================
-- TABLES
-- ============================================================

-- ── scrape_runs — one row per scrape job ────────────────────
CREATE TABLE IF NOT EXISTS scrape_runs (
  id                  UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  owner_id            UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  queries             TEXT[],
  lat                 NUMERIC(10,7),
  lng                 NUMERIC(10,7),
  zoom                INTEGER,
  country_code        TEXT,
  language            TEXT,
  results_per_query   INTEGER,
  leads_found         INTEGER,
  leads_new           INTEGER,
  leads_updated       INTEGER,
  status              TEXT DEFAULT 'running',  -- 'running', 'success', 'error'
  started_at          TIMESTAMPTZ DEFAULT NOW(),
  completed_at        TIMESTAMPTZ,
  error_message       TEXT
);

-- ── enrichment_runs — one row per website-enrichment job ────
CREATE TABLE IF NOT EXISTS enrichment_runs (
  id                      UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  owner_id                UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  leads_processed         INTEGER,
  emails_found            INTEGER,
  hard_blocked            INTEGER,
  sitemap_fallback_used   INTEGER,
  sitemap_helped          INTEGER,
  status                  TEXT DEFAULT 'running',
  started_at              TIMESTAMPTZ DEFAULT NOW(),
  completed_at            TIMESTAMPTZ,
  error_message           TEXT
);

-- ── leads — the core table (composite key: owner_id + place_id) ──
CREATE TABLE IF NOT EXISTS leads (
  owner_id              UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  place_id              TEXT NOT NULL,
  business_name         TEXT NOT NULL,
  category              TEXT,
  full_address          TEXT,
  city                  TEXT,
  state                 TEXT,
  zip                   TEXT,
  phone                 TEXT,
  website               TEXT,
  google_rating         NUMERIC(3,1),
  review_count          INTEGER DEFAULT 0,
  maps_description      TEXT,
  opening_hours         TEXT,
  google_maps_url       TEXT,
  latitude              NUMERIC(10,7),
  longitude             NUMERIC(10,7),
  source_query          TEXT,
  source_lat            NUMERIC(10,7),
  source_lng            NUMERIC(10,7),
  source_country_code   TEXT DEFAULT 'us',
  source_language       TEXT DEFAULT 'en',
  scrape_run_id         UUID REFERENCES scrape_runs(id) ON DELETE SET NULL,  -- links a lead to the run that found it
  -- Per-user annotations (referenced by the UI but missing from v1)
  notes                 TEXT,
  is_starred            BOOLEAN DEFAULT FALSE,
  scraped_at            TIMESTAMPTZ DEFAULT NOW(),
  created_at            TIMESTAMPTZ DEFAULT NOW(),
  updated_at            TIMESTAMPTZ DEFAULT NOW(),
  PRIMARY KEY (owner_id, place_id)
);

-- ── lead_enrichment — 1:1 with a lead (website crawl results) ──
CREATE TABLE IF NOT EXISTS lead_enrichment (
  id                  UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  owner_id            UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  place_id            TEXT NOT NULL,
  -- Contact data
  email               TEXT,
  all_emails_found    TEXT,
  website_phone       TEXT,
  all_phones_found    TEXT,
  owner_name          TEXT,
  -- Social platforms
  linkedin_profiles   TEXT,   -- individual linkedin.com/in/ URLs
  linkedin            TEXT,   -- company page
  facebook            TEXT,
  instagram           TEXT,
  twitter             TEXT,
  youtube             TEXT,
  tiktok              TEXT,
  -- Metadata
  company_description TEXT,
  email_valid         TEXT,   -- 'valid', 'no MX', 'check failed', or empty
  crawl_status        TEXT,   -- 'ok (N/3 pages)', 'blocked - ...', 'no website'
  sitemap_used        BOOLEAN DEFAULT FALSE,
  pages_crawled       INTEGER DEFAULT 0,
  enriched_at         TIMESTAMPTZ DEFAULT NOW(),
  created_at          TIMESTAMPTZ DEFAULT NOW(),
  updated_at          TIMESTAMPTZ DEFAULT NOW(),
  CONSTRAINT lead_enrichment_owner_place_unique UNIQUE (owner_id, place_id),
  CONSTRAINT lead_enrichment_lead_fk
    FOREIGN KEY (owner_id, place_id) REFERENCES leads(owner_id, place_id) ON DELETE CASCADE
);

-- ── lead_errors — append-only failure log ───────────────────
CREATE TABLE IF NOT EXISTS lead_errors (
  id              UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  owner_id        UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  place_id        TEXT,          -- soft reference (log survives lead deletion)
  run_id          UUID,
  run_type        TEXT,          -- 'scrape' or 'enrich'
  error_type      TEXT,          -- 'HARD_BLOCKED', 'NO_EMAIL_FOUND', etc.
  error_details   TEXT,
  url_attempted   TEXT,
  ua_used         TEXT,
  http_status     INTEGER,
  created_at      TIMESTAMPTZ DEFAULT NOW()
  -- No unique constraint: intentionally append-only, one row per error per run
);

-- ── sender_profiles — outreach sender identities / pitch library ──
CREATE TABLE IF NOT EXISTS sender_profiles (
  id                  UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  owner_id            UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  profile_name        TEXT NOT NULL,           -- "My agency pitch", "My SaaS pitch"
  owner_name          TEXT NOT NULL,           -- sender's actual name
  company_name        TEXT NOT NULL,
  service_description TEXT NOT NULL,           -- what you do / offer
  value_proposition   TEXT,                    -- what makes you different
  target_industry     TEXT,                    -- e.g. "property management", "dental"
  is_default          BOOLEAN DEFAULT FALSE,   -- this tenant's fallback profile
  created_at          TIMESTAMPTZ DEFAULT NOW(),
  updated_at          TIMESTAMPTZ DEFAULT NOW()
);

-- At most one default profile per tenant
CREATE UNIQUE INDEX IF NOT EXISTS idx_sender_profiles_one_default
  ON sender_profiles(owner_id) WHERE is_default;

-- ── lead_outreach — generated messages per lead/profile/channel ──
CREATE TABLE IF NOT EXISTS lead_outreach (
  id                       UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  owner_id                 UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  place_id                 TEXT NOT NULL,
  profile_id               UUID REFERENCES sender_profiles(id) ON DELETE SET NULL,
  channel                  TEXT NOT NULL CHECK (channel IN ('email', 'linkedin', 'whatsapp')),
  tone                     TEXT NOT NULL DEFAULT 'professional' CHECK (tone IN ('professional', 'conversational', 'direct')),
  subject_line             TEXT,
  message_body             TEXT NOT NULL,
  linkedin_connection_note TEXT,
  whatsapp_link            TEXT,
  personalization_score    INTEGER CHECK (personalization_score BETWEEN 1 AND 5),
  personalization_notes    TEXT,
  status                   TEXT DEFAULT 'draft' CHECK (status IN ('draft', 'sent', 'replied')),
  sent_at                  TIMESTAMPTZ,
  model_used               TEXT,               -- 'groq-llama3.3-70b', 'gemini-2.0-flash', 'failed'
  generated_at             TIMESTAMPTZ DEFAULT NOW(),
  created_at               TIMESTAMPTZ DEFAULT NOW(),
  CONSTRAINT lead_outreach_unique UNIQUE (owner_id, place_id, profile_id, channel),
  CONSTRAINT lead_outreach_lead_fk
    FOREIGN KEY (owner_id, place_id) REFERENCES leads(owner_id, place_id) ON DELETE CASCADE
);

-- ── lead_deep_enrichment — premium 2-pass LLM crawl (per run) ──
-- Written by workflow 05 (MEE — Deep Enrich); read by /api/deep-enrich.
CREATE TABLE IF NOT EXISTS lead_deep_enrichment (
  id                       UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  owner_id                 UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  place_id                 TEXT NOT NULL,
  status                   TEXT DEFAULT 'running',   -- 'running', 'success', 'error'
  triggered_by             TEXT,                     -- 'manual', 'bulk', ...
  -- LLM page-selection pass
  pages_visited            JSONB,                    -- array of URLs the crawler fetched
  page_selection_rationale TEXT,
  -- LLM extraction pass
  personal_contacts        JSONB,                    -- [{name,title,email,phone,linkedin,source_url}]
  generic_contacts         JSONB,                    -- [{email/phone, type}]
  social_profiles          JSONB,
  confidence               NUMERIC(3,2),             -- 0.00 – 1.00
  llm_notes                TEXT,
  -- Quick-filter flags derived from the extraction
  has_personal_email       BOOLEAN DEFAULT FALSE,
  has_personal_phone       BOOLEAN DEFAULT FALSE,
  has_owner_name           BOOLEAN DEFAULT FALSE,
  personal_contact_count   INTEGER DEFAULT 0,
  -- Run bookkeeping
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

-- ============================================================
-- INDEXES  (owner_id-first: RLS filters on owner_id on every query)
-- ============================================================

CREATE INDEX IF NOT EXISTS idx_leads_owner                ON leads(owner_id);
CREATE INDEX IF NOT EXISTS idx_leads_owner_city           ON leads(owner_id, city);
CREATE INDEX IF NOT EXISTS idx_leads_owner_state          ON leads(owner_id, state);
CREATE INDEX IF NOT EXISTS idx_leads_owner_scraped_at     ON leads(owner_id, scraped_at DESC);
CREATE INDEX IF NOT EXISTS idx_leads_scrape_run           ON leads(scrape_run_id);
CREATE INDEX IF NOT EXISTS idx_leads_starred              ON leads(owner_id) WHERE is_starred;

CREATE INDEX IF NOT EXISTS idx_enrichment_owner_place     ON lead_enrichment(owner_id, place_id);
CREATE INDEX IF NOT EXISTS idx_enrichment_email           ON lead_enrichment(owner_id, email);

CREATE INDEX IF NOT EXISTS idx_errors_owner               ON lead_errors(owner_id);
CREATE INDEX IF NOT EXISTS idx_errors_run_id              ON lead_errors(run_id);
CREATE INDEX IF NOT EXISTS idx_errors_error_type          ON lead_errors(error_type);

CREATE INDEX IF NOT EXISTS idx_scrape_runs_owner_status   ON scrape_runs(owner_id, status);
CREATE INDEX IF NOT EXISTS idx_enrichment_runs_owner      ON enrichment_runs(owner_id, status);

CREATE INDEX IF NOT EXISTS idx_sender_profiles_owner      ON sender_profiles(owner_id);
CREATE INDEX IF NOT EXISTS idx_lead_outreach_owner_place  ON lead_outreach(owner_id, place_id);
CREATE INDEX IF NOT EXISTS idx_lead_outreach_status       ON lead_outreach(owner_id, status);

CREATE INDEX IF NOT EXISTS idx_deep_enrich_owner_place    ON lead_deep_enrichment(owner_id, place_id);
CREATE INDEX IF NOT EXISTS idx_deep_enrich_created        ON lead_deep_enrichment(owner_id, place_id, created_at DESC);

-- ============================================================
-- AUTO-UPDATE TRIGGERS (updated_at)
-- ============================================================

CREATE OR REPLACE FUNCTION update_updated_at_column()
RETURNS TRIGGER AS $$
BEGIN
  NEW.updated_at = NOW();
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS update_leads_updated_at ON leads;
CREATE TRIGGER update_leads_updated_at
  BEFORE UPDATE ON leads
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

DROP TRIGGER IF EXISTS update_enrichment_updated_at ON lead_enrichment;
CREATE TRIGGER update_enrichment_updated_at
  BEFORE UPDATE ON lead_enrichment
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

DROP TRIGGER IF EXISTS update_sender_profiles_updated_at ON sender_profiles;
CREATE TRIGGER update_sender_profiles_updated_at
  BEFORE UPDATE ON sender_profiles
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

-- Auto-set sent_at when outreach status changes to 'sent'
CREATE OR REPLACE FUNCTION set_outreach_sent_at()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.status = 'sent' AND (OLD.status IS DISTINCT FROM 'sent') THEN
    NEW.sent_at = NOW();
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS trg_outreach_sent_at ON lead_outreach;
CREATE TRIGGER trg_outreach_sent_at
  BEFORE UPDATE ON lead_outreach
  FOR EACH ROW EXECUTE FUNCTION set_outreach_sent_at();

-- ============================================================
-- ROW-LEVEL SECURITY
-- ------------------------------------------------------------
-- One policy per table: a signed-in user may touch a row only when
-- its owner_id equals their auth.uid(). USING gates SELECT/UPDATE/
-- DELETE; WITH CHECK gates INSERT/UPDATE so a user cannot write a row
-- owned by someone else. The service_role key (used by n8n) has
-- BYPASSRLS, so background jobs still write freely — they are trusted
-- to stamp the correct owner_id from the webhook payload.
-- ============================================================

ALTER TABLE leads                ENABLE ROW LEVEL SECURITY;
ALTER TABLE lead_enrichment      ENABLE ROW LEVEL SECURITY;
ALTER TABLE lead_errors          ENABLE ROW LEVEL SECURITY;
ALTER TABLE scrape_runs          ENABLE ROW LEVEL SECURITY;
ALTER TABLE enrichment_runs      ENABLE ROW LEVEL SECURITY;
ALTER TABLE sender_profiles      ENABLE ROW LEVEL SECURITY;
ALTER TABLE lead_outreach        ENABLE ROW LEVEL SECURITY;
ALTER TABLE lead_deep_enrichment ENABLE ROW LEVEL SECURITY;

-- Same policy shape on every table — create them in a loop to stay DRY.
DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'leads','lead_enrichment','lead_errors','scrape_runs',
    'enrichment_runs','sender_profiles','lead_outreach','lead_deep_enrichment'
  ]
  LOOP
    EXECUTE format('DROP POLICY IF EXISTS tenant_isolation ON %I;', t);
    EXECUTE format(
      'CREATE POLICY tenant_isolation ON %I FOR ALL TO authenticated '
      || 'USING (owner_id = auth.uid()) WITH CHECK (owner_id = auth.uid());', t);
  END LOOP;
END $$;

-- ============================================================
-- LEAD QUALITY SCORING FUNCTION  (unchanged from v1)
-- Scores each enriched lead 0-100 across four blocks:
--   A) Contact reachability  (max 48)
--   B) Data depth            (max 22)
--   C) Business legitimacy   (max 25)
--   D) LLM personalization   (max 10, bonus)
-- Penalties: hard-blocked (-10), no website (cap at 25)
-- ============================================================

CREATE OR REPLACE FUNCTION compute_lead_quality_score(
  p_website             TEXT,
  p_google_rating       NUMERIC,
  p_review_count        INTEGER,
  p_maps_description    TEXT,
  p_opening_hours       TEXT,
  p_email               TEXT,
  p_email_valid         TEXT,
  p_website_phone       TEXT,
  p_owner_name          TEXT,
  p_company_description TEXT,
  p_crawl_status        TEXT,
  p_pages_crawled       INTEGER,
  p_sitemap_used        BOOLEAN,
  p_linkedin_profiles   TEXT,
  p_best_personalization_score INTEGER
) RETURNS INTEGER AS $$
DECLARE
  score          INTEGER := 0;
  email_domain   TEXT;
  website_domain TEXT;
  is_free_email  BOOLEAN := FALSE;
BEGIN
  -- BLOCK A: CONTACT REACHABILITY (max 48)
  IF p_email_valid = 'valid' THEN score := score + 25;
  ELSIF p_email IS NOT NULL AND p_email != '' THEN score := score + 12;
  END IF;

  IF p_email IS NOT NULL AND p_email != '' THEN
    email_domain := LOWER(SPLIT_PART(p_email, '@', 2));
    is_free_email := email_domain = ANY(ARRAY[
      'gmail.com','yahoo.com','hotmail.com','outlook.com','icloud.com',
      'aol.com','yahoo.co.in','rediffmail.com','live.com','msn.com'
    ]);
    IF NOT is_free_email THEN
      IF p_website IS NOT NULL AND p_website != '' THEN
        website_domain := LOWER(REGEXP_REPLACE(p_website,'^https?://(www\.)?([^/?#]+).*$','\2'));
        IF email_domain = website_domain THEN score := score + 8;
        ELSE score := score + 4; END IF;
      ELSE score := score + 4; END IF;
    END IF;
  END IF;

  IF p_owner_name IS NOT NULL AND p_owner_name != ''         THEN score := score + 7; END IF;
  IF p_website_phone IS NOT NULL AND p_website_phone != ''   THEN score := score + 5; END IF;
  IF p_linkedin_profiles IS NOT NULL AND p_linkedin_profiles != '' THEN score := score + 3; END IF;

  -- BLOCK B: DATA DEPTH (max 22)
  IF    p_pages_crawled >= 3 THEN score := score + 12;
  ELSIF p_pages_crawled >= 1 THEN score := score + 7; END IF;

  IF p_company_description IS NOT NULL THEN
    IF    LENGTH(p_company_description) > 100 THEN score := score + 8;
    ELSIF LENGTH(p_company_description) > 20  THEN score := score + 4; END IF;
  END IF;

  IF p_sitemap_used = TRUE THEN score := score + 2; END IF;

  -- BLOCK C: BUSINESS LEGITIMACY (max 25)
  IF    p_google_rating >= 4.5 THEN score := score + 10;
  ELSIF p_google_rating >= 4.0 THEN score := score + 7;
  ELSIF p_google_rating >= 3.5 THEN score := score + 4;
  ELSIF p_google_rating >= 3.0 THEN score := score + 2; END IF;

  IF    p_review_count IS NULL OR p_review_count = 0 THEN score := score - 5;
  ELSIF p_review_count < 5  THEN score := score - 3;
  ELSIF p_review_count < 10 THEN score := score + 1;
  ELSIF p_review_count < 20 THEN score := score + 3;
  ELSIF p_review_count < 50 THEN score := score + 5;
  ELSE                           score := score + 8; END IF;

  IF p_maps_description IS NOT NULL AND p_maps_description != '' THEN score := score + 4; END IF;
  IF p_opening_hours IS NOT NULL AND p_opening_hours != ''       THEN score := score + 3; END IF;

  -- BLOCK D: LLM PERSONALIZATION BONUS (max 10)
  IF    p_best_personalization_score >= 5 THEN score := score + 10;
  ELSIF p_best_personalization_score >= 4 THEN score := score + 7;
  ELSIF p_best_personalization_score >= 3 THEN score := score + 4; END IF;

  -- PENALTIES
  IF p_crawl_status LIKE 'blocked%' THEN score := score - 10; END IF;

  -- Hard gate: no website caps score at 25
  IF p_website IS NULL OR p_website = '' THEN
    RETURN GREATEST(0, LEAST(25, score));
  END IF;

  RETURN GREATEST(0, LEAST(100, score));
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- ============================================================
-- VIEW: leads_full
-- ------------------------------------------------------------
-- security_invoker = on  →  the view runs with the QUERYING user's
-- privileges, so RLS on the underlying tables still applies. Without
-- this, a view runs as its owner and would silently leak every
-- tenant's rows. (Requires Postgres 15+, which Supabase provides.)
-- ============================================================

DROP VIEW IF EXISTS leads_full;
CREATE VIEW leads_full
WITH (security_invoker = on) AS
SELECT
  l.*,
  e.email,
  e.all_emails_found,
  e.website_phone,
  e.all_phones_found,
  e.owner_name,
  e.linkedin_profiles,
  e.linkedin,
  e.facebook,
  e.instagram,
  e.twitter,
  e.youtube,
  e.tiktok,
  e.company_description,
  e.email_valid,
  e.crawl_status,
  e.sitemap_used,
  e.pages_crawled,
  e.enriched_at,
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
    owner_id,
    place_id,
    MAX(personalization_score) FILTER (
      WHERE model_used IS NOT NULL AND model_used != 'failed'
    ) AS best_personalization_score,
    -- "best" status: replied (3) > sent (2) > draft (1)
    (ARRAY['draft','sent','replied'])[
      MAX(CASE status WHEN 'replied' THEN 3 WHEN 'sent' THEN 2 WHEN 'draft' THEN 1 ELSE 0 END)
    ] AS best_outreach_status
  FROM lead_outreach
  GROUP BY owner_id, place_id
) lo ON lo.owner_id = l.owner_id AND lo.place_id = l.place_id;

-- Let signed-in users read the view (RLS on base tables does the scoping)
GRANT SELECT ON leads_full TO authenticated;

-- ============================================================
-- REALTIME
-- ------------------------------------------------------------
-- Stream row changes to the dashboard. RLS applies to Realtime too, so a
-- user only receives changes to their own rows. REPLICA IDENTITY FULL puts
-- owner_id on UPDATE/DELETE events so the policy can be evaluated there.
-- ============================================================

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['leads','lead_enrichment','scrape_runs','lead_outreach'] LOOP
    EXECUTE format('ALTER TABLE public.%I REPLICA IDENTITY FULL;', t);
    IF NOT EXISTS (
      SELECT 1 FROM pg_publication_tables
      WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = t
    ) THEN
      EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I;', t);
    END IF;
  END LOOP;
END $$;
