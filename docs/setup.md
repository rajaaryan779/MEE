# Setup Guide

## 1. Supabase

1. Create a new project at [supabase.com](https://supabase.com).
2. Open the SQL Editor and run **`database/schema.sql`** (fresh install).
   - Already running the old single-tenant schema? Run
     **`database/migrations/002_multi_tenancy.sql`** instead — read its header
     first and set the backfill owner UUID — then **`003_realtime.sql`** to
     enable live dashboard updates. (`schema.sql` already includes both for
     fresh installs.)
3. Note your project ref (in the project URL), the **anon/publishable key**,
   and the **service-role key** (Settings → API).

## 2. SerpAPI

1. Sign up at [serpapi.com](https://serpapi.com) — free tier gives 100 searches/month.
2. Copy your API key. (It goes into the n8n workflow, not `.env.local`.)

## 3. Groq (outreach + deep-enrich)

1. Sign up at [console.groq.com](https://console.groq.com) — free tier, no card.
2. Create an API key. Free limits are ample for ~50 leads/run.

## 4. n8n

1. Install: `npm install -g n8n` (or `docker run -p 5678:5678 n8nio/n8n`).
2. Start it: `n8n start`.

## 5. Import workflows

Import all **five** workflows (Settings → Import from File), in order:

- `workflows/01_mee-scraper.json`
- `workflows/02_mee-enrichment.json`
- `workflows/03_mee-combined.json`
- `workflows/04_mee-outreach.json`
- `workflows/05_mee-deep-enrich.json`

In each imported workflow, replace the placeholders:

- `YOUR_SUPABASE_PROJECT_REF` → your project ref.
- `YOUR_SUPABASE_SERVICE_ROLE_KEY` → your **service-role** key. This is required:
  the app uses Row-Level Security, and n8n writes as a trusted backend that
  bypasses RLS while stamping `owner_id` on each row.
- `YOUR_SERPAPI_KEY`, `YOUR_GROQ_API_KEY` → your keys.

Then activate all five workflows.

## 6. App environment

1. Copy `.env.example` to `.env.local`.
2. Fill in the Supabase URL + keys, `NEXT_PUBLIC_N8N_URL`, `MEE_WEBHOOK_SECRET`
   (must match what your workflows check), and the Gmail values.
3. `npm install` then `npm run dev` → http://localhost:3000.

## 7. Create your account + a sender profile

1. Sign up in the app (`/signup`) — this creates your tenant.
2. Create a sender profile from the **Profiles** page, or via SQL (replace
   `<your-auth-user-uuid>`, found in Authentication → Users):

```sql
INSERT INTO sender_profiles
  (owner_id, profile_name, owner_name, company_name, service_description, value_proposition, target_industry, is_default)
VALUES (
  '<your-auth-user-uuid>',
  'My default pitch', 'Your Name', 'Your Company',
  'One sentence: what you do and who you help',
  'One sentence: why choose you over alternatives',
  'property management',  -- your target industry
  true
);
```

## 8. Test run

Trigger a scrape from the **New Search** screen, or hit the webhook directly:

```bash
curl -X POST "http://localhost:5678/webhook/mee-run" \
  -H "Content-Type: application/json" \
  -H "X-Webhook-Secret: <your MEE_WEBHOOK_SECRET>" \
  -d '{
    "query": "dentists",
    "lat": 40.7128, "lng": -74.006,
    "zoom": 12, "countryCode": "us",
    "owner_id": "<your-auth-user-uuid>"
  }'
```

Check the `leads` and `lead_enrichment` tables for results.

## Finding coordinates

Right-click a spot in Google Maps and click the coordinates at the top of the
menu. Zoom 12 ≈ 10-mile radius, 11 wider, 14 tighter.

## SerpAPI quota

Each `/mee-scrape` or `/mee-run` query uses 1 SerpAPI credit. Free tier: 100/month;
paid starts at $50/month for 5,000.
