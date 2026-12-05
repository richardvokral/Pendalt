# Pendalt web: backend and admin

Next.js on **Vercel** with **Neon** Postgres, through Drizzle. This first version
is an admin for one person. It covers four things:

- **Database**: shows which migrations are applied and applies new ones with a button.
- **API keys**: OpenAI, Anthropic and Soniox keys. They are stored encrypted in
  the database, never in env vars.
- **Models**: you choose the transcription model and the summary model, and you
  can change them at any time.
- **Playground**: upload an audio file, transcribe it, then summarize it with any
  model, to compare the providers.

The phone does not upload anything yet. The **Devices** page already issues the
tokens it will use.

## Environment variables (3)

| Name | What | How |
|---|---|---|
| `DATABASE_URL` | Neon connection string | Set for you by Vercel's Neon integration |
| `ADMIN_PASSWORD` | The admin login password, 12+ characters | You choose it |
| `APP_SECRET` | Signs the login cookie and encrypts the stored API keys, 32+ characters | `openssl rand -base64 48` |

⚠️ If you change `APP_SECRET`, everyone is logged out and the stored API keys
can no longer be read. Enter the keys again on the **API keys** page. Changing
`ADMIN_PASSWORD` only affects new logins.

## Deploy (Vercel + Neon)

1. **Vercel → Add New → Project →** import this GitHub repository.
   - **Root Directory: `web`** (important: the repository also holds the Flutter app).
   - Framework: Next.js (detected). Leave the build settings as they are.
2. In the project, open **Storage → Create Database → Neon** (or connect an
   existing Neon database) and connect it to the project. This sets `DATABASE_URL`.
3. Open **Settings → Environment Variables** and add `ADMIN_PASSWORD` and `APP_SECRET`
   (Production, and Preview if you use preview deployments).
4. **Deployments → Redeploy** so the new variables are used.
5. Open the site, log in, and work through the admin in this order:
   1. **Overview**: every variable should read `set` and the database should show a version.
      Click **Apply migrations**.
   2. **API keys**: paste your keys. **Test** lists the models each key can use.
   3. **Models**: choose the transcription and summary provider and model.
      The defaults are OpenAI `gpt-transcribe` (Czech + English) and OpenAI `gpt-6.2-sol`.
   4. **Playground**: upload a short recording (`.ogg` from the app's
      *Export & check* works) and compare the results.

Each push to `main` redeploys. When a push adds a migration, the Overview page
lists it as pending until you click **Apply migrations**.

## Switching models

| Job | Providers | Notes |
|---|---|---|
| Transcription | **OpenAI** (`gpt-transcribe`) | Text and detected languages, with no speaker labels or timestamps. The language list, keywords and a context prompt help with Czech names. |
| | **Soniox** (`stt-async-v6`) | Speaker labels ("Speaker 1: …"), timestamps, and Czech/English switching within a sentence. Keywords go in as context terms. |
| Summary | **OpenAI** (`gpt-6.2-sol`, …) | Responses API. Effort maps to reasoning effort. |
| | **Anthropic** (`claude-sonnet-5-5`, `claude-opus-5-5`, …) | Messages API (streamed). Effort maps to output effort. |

The **Models** page saves the default. On a transcript's page you can summarize
again with any provider or model, and every summary is kept next to the others
so you can compare them. Model names are free text, so a new model only needs
its name typed in, not a deploy. To add a **new provider**, write one file in
`src/providers/transcription/` or `src/providers/summary/` and list it in
`src/providers/registry.ts`.

## Limits of this version

- **Upload size**: Vercel accepts request bodies up to 4.5 MB, so the playground
  takes files up to 4.3 MB. That is roughly half an hour of the pendant's Opus
  audio during continuous speech (≈ 2.5 kB/s), more if there are silences.
  Longer files will need direct upload to object storage.
- **Duration**: transcription runs inside the request (`maxDuration` 300 s). That
  is fine for playground clips. Background processing comes with phone upload.
- **One user**: login is the single `ADMIN_PASSWORD`. Every table has a `user_id`
  and the session stores who is logged in, so adding more users later needs a
  login with a user name or email and a password hash (the `users` table already has
  those columns), not a data migration. A partial unique index allows only one
  `owner`.

## Development

```bash
cd web
npm install
cp .env.example .env.local      # then fill in the three variables
npm run dev                     # http://localhost:3000
npm test                        # vitest: in-memory Postgres (PGlite) + mocked provider APIs
npm run lint && npm run typecheck
```

**Changing the schema** (`src/db/schema.ts`):

```bash
npm run db:generate   # drizzle-kit writes drizzle/NNNN_*.sql, then it is bundled into src/db/migrations.generated.ts
```

Commit both. CI fails if the schema and the migrations disagree. Migrations
are bundled into the code so that the deployed app can apply them without reading
files. They are recorded in drizzle's own `drizzle.__drizzle_migrations` table,
with the same hashes, so `drizzle-kit migrate` and the admin button agree.

The tests make no network calls and need no keys or database. CI
(`.github/workflows/web.yml`) runs lint, types, tests, the migration check and
`next build` on every push that touches `web/`.

## Layout

```
src/
├── app/
│   ├── login/            # password form (server action)
│   ├── admin/            # Overview, API keys, Models, Playground, Devices
│   └── api/v1/ping       # device-token check for the phone (more endpoints later)
├── db/                   # Drizzle schema, Neon client, bundled migrations + migrator
├── lib/                  # env, crypto, session, users, keys, settings, devices, records, pipeline
└── providers/            # transcription/{openai,soniox}, summary/{openai,anthropic}, registry
```
