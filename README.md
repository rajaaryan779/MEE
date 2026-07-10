# Growth Engine

A B2B lead-generation and AI cold-outreach platform. It scrapes local
businesses from Google Maps, enriches each one by crawling its website for
contact data, scores every lead for quality, and generates personalized
outreach with an LLM — all behind an authenticated, multi-tenant dashboard.

> **Stack:** Next.js 14 (App Router) · TypeScript · Supabase (Postgres + Auth + RLS) · n8n · SerpAPI · Groq (Llama 3.3 70B) · Tailwind + shadcn/ui

---

## What it does

```
Search Google Maps ──▶ Scrape businesses ──▶ Enrich websites ──▶ Score leads ──▶ Generate outreach ──▶ Send & track
   (SerpAPI)              (place data)         (emails, phones,     (0–100 quality    (Groq LLM,           (Gmail, draft →
                                                owners, socials)     rubric in SQL)    per-industry)        sent → replied)
```

1. **Scrape** — pick an area on a map and a search term; SerpAPI returns matching businesses, deduplicated and stored.
2. **Enrich** — for each business, fetch its homepage / contact / about pages (with dual user-agents and a sitemap fallback) and extract emails, phones, owner names, and social profiles via layered heuristics + JSON-LD, then validate emails with a live DNS MX lookup.
3. **Score** — a deterministic Postgres function rates every lead 0–100 across contact reachability, data depth, business legitimacy, and personalization.
4. **Outreach** — an LLM writes per-lead email / LinkedIn / WhatsApp messages, tuned by channel, tone, and industry-specific pain points.
5. **Send & track** — send email via Gmail and move each lead through a draft → sent → replied pipeline.

## Architecture

The Next.js app is a thin, secure control plane; the heavy, long-running
work (scraping, crawling, LLM calls) runs in **n8n** so it isn't bound by
serverless timeouts.

```
┌─────────────┐     ┌──────────────────┐     ┌────────────────────┐
│  Browser    │────▶│ Next.js API      │────▶│ n8n workflows      │
│  dashboard  │◀────│ (auth + forward) │     │ (scrape/enrich/    │
└─────┬───────┘     └────────┬─────────┘     │  outreach/deep)    │
      │ RLS-scoped reads      │ Gmail (SMTP)  └─────────┬──────────┘
      ▼                       ▼                         │ service-role
┌──────────────────────────────────────────────────────▼──────────┐
│  Supabase Postgres  +  Auth  +  Row-Level Security               │
└──────────────────────────────────────────────────────────────────┘
        external services called by n8n: SerpAPI · Groq · DNS · OSRM
```

- **Reads** go straight from the browser to Supabase using the user's JWT, so **Row-Level Security scopes every query** to the signed-in user.
- **Writes / jobs** go through the API routes to n8n, which writes back to Supabase with the service-role key, stamping `owner_id` on every row.

See [`docs/architecture/multi-tenancy.md`](docs/architecture/multi-tenancy.md) for the tenancy design.

## Notable engineering

- **Lead-quality scoring in SQL** — a single `IMMUTABLE` Postgres function
  (`compute_lead_quality_score`) surfaced through the `leads_full` view, so
  the score is consistent, sortable, and can never drift between front and back end.
- **Resilient enrichment** — dual user-agent retries + sitemap fallback to get
  past basic bot-blocking; email candidates are noise-filtered and relevance-scored
  (prefers `info@`, domain-matching, and locality signals) before a DNS MX check.
- **Multi-tenant by construction** — composite `(owner_id, place_id)` keys and
  RLS on all eight tables mean tenant isolation is enforced by Postgres, not by
  hopeful application code.
- **Near-me distances** — leads are ranked by real driving distance (OSRM) with a
  versioned client cache, retry/backoff, and sanity flooring.

## Project structure

```
app/              Next.js routes — (auth) pages, (dashboard) pages, api/ routes
components/       React UI — leads table, detail panel, outreach, insights, search
lib/              Supabase clients, n8n helper, types, formatting utils
database/
  schema.sql      Canonical multi-tenant schema (fresh install)
  migrations/     Incremental upgrades (002 = single-tenant → multi-tenant)
workflows/        n8n workflows (01 scrape · 02 enrich · 03 combined · 04 outreach · 05 deep-enrich)
docs/             setup guide + architecture notes
```

## Getting started

1. `npm install`
2. Create a Supabase project and run `database/schema.sql` in the SQL editor.
3. Copy `.env.example` to `.env.local` and fill in the values.
4. Import the `workflows/*.json` into n8n, set the SerpAPI/Groq/Supabase
   credentials, and activate them.
5. `npm run dev` and open http://localhost:3000

Full walkthrough: [`docs/setup.md`](docs/setup.md).

## Security model

- Auth and per-tenant data isolation via Supabase Auth + Row-Level Security.
- Secrets never reach the browser: SerpAPI/Groq keys live in n8n; the
  service-role key and Gmail credentials are server-only.
- API routes verify the session before forwarding anything to n8n, which
  additionally checks a shared webhook secret.

## Roadmap

- [ ] Wire the n8n workflow changes on a live instance and run the two-user
      isolation test (see the multi-tenancy doc).
- [x] Real-time dashboard updates via Supabase Realtime.
- [ ] Email sequences + reply detection.
- [ ] Multi-provider LLM fallback (Groq → Gemini).
- [ ] Test suite + CI.

## Attribution

Originally developed at **Oyelabs**. If you're publishing or extending this,
keep this attribution and describe your own contributions accurately.
<!-- TODO: confirm with the team how contributors should be credited before making the repo public. -->
