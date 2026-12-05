# Speech recognition plan (after M1)

> **Status: partly built (M2).** `web/` (Next.js on Vercel + Neon Postgres) has
> the switchable providers and an admin with a playground: upload a file,
> transcribe it, summarize it, compare models. See `web/README.md`.
> **Not built yet:** phone upload, object storage, background processing,
> chunking on the phone, conversation splitting.
> Prices and model names were checked against the vendors' docs on 2026-12-05;
> check them again before relying on them.

## Summary

| Job | Choice | Why |
|---|---|---|
| Find speech | On the phone, free: timeline gaps, then voice detection if needed | Never pay for or transcribe silence |
| Transcribe | **Switchable** (built): OpenAI `gpt-transcribe` (default), Soniox | OpenAI accepts our Ogg Opus as-is, $0.27 per audio hour. Soniox for speaker labels |
| Split / title / summarize | **Switchable** (built): OpenAI (default, `gpt-6.2-sol`) or Claude (Haiku/Sonnet/Opus 5.5) | Chosen on the admin's Models page; compare in the playground |
| Audio files | **Neon Object Storage** (instead of R2) | Same project as the database; uploads can trigger a function |
| Text + metadata | **Neon Postgres** | Already the user's stack |
| Background work | Not decided: **Neon Functions** (started by uploads) or Vercel | Long-running; today transcription runs inside the request (playground only) |
| Web | **Vercel** (built: admin) | Next.js + Drizzle on Neon |

## Transcription

**Claude can't transcribe.** The Claude API takes text and images only ("All
current models support text and image input, text output"). Claude is used
after transcription.

**OpenAI: use only `gpt-transcribe`.** `whisper-1`, `gpt-4o-transcribe`,
`gpt-4o-mini-transcribe` and `gpt-4o-transcribe-diarize` are deprecated
(2026-08-26) and shut down on **2027-02-26**. Don't build on them. OpenAI gave
no reason for dropping the speaker-labelling (`-diarize`) model and has no
replacement or date for one; its support said so in public. `gpt-transcribe`
returns only text and the detected languages. **For "who said what", use Soniox.**

| | OpenAI `gpt-transcribe` | Soniox (async) |
|---|---|---|
| Price | $0.0045/min ≈ **$0.27 per audio hour** | ≈ **$0.10 per audio hour** |
| Input | `ogg` accepted, 25 MB per file | 60 min per file |
| Timestamps | none (text + detected language only) | per word |
| Who spoke | no | yes, included |
| Czech | supported, accuracy unmeasured | supported, accuracy unmeasured |
| Account | key already set up | new account |

- **Missing timestamps are fine.** The phone cuts the speech chunks and knows
  each chunk's exact start time from the recording timeline. One chunk per
  request, so each piece of text gets its chunk's time (5–60 s resolution).
  What's lost is who said what. If speaker labels matter, use Soniox.
- **Price doesn't decide it.** At a heavy 2 h of speech a day: $0.54 vs $0.20,
  about $16 vs $6 a month. Czech accuracy decides.
- **Bake-off before committing.** Run both on the same ~20 real chunks of the
  user's Czech speech and compare by reading. It costs cents.
- **Request hints:** `languages: ["cs", "en"]`, and a `prompt` with the previous
  chunk's text plus names the user uses often (context across chunk boundaries).
- **Keep transcription behind one small interface** so switching provider is a
  one-file change.

## Claude after transcription

- **Per conversation, Haiku 5.5** (from $0.10 / $0.50 per million tokens in/out):
  title, tags, and whether two neighbouring chunks belong to one conversation.
  A fixed time-gap rule can't decide that.
- **Per day, Sonnet 5.5** ($2 / $10) **or Opus 5.5** ($4 / $20): daily summary.
  A heavy day is roughly 30–40k tokens of transcript: about $0.10 (Sonnet) to
  $0.20 (Opus) a day. Nightly runs through the Batch API cost half.

"One run" means one automatic pass per conversation or per day (upload →
transcribe → Claude → database), not one model from audio to summary. OpenAI's
audio chat models could take audio straight in, but lose the word-for-word
transcript and timestamps.

## Finding speech (on the phone, before any API call)

1. **Timeline gaps.** If the pendant stores only speech (the first backlog
   looked like it: 21 s of audio over 10 minutes), the gaps in the merged
   timeline are the silences, and chunking is free. `ContinuityStats` and
   `ConversationSegmenter` already find gaps.
2. **If live audio streams continuously**, add voice detection on the phone
   (Silero, e.g. the `vad` or `vad_plus` package; needs an Opus decoder on the
   phone).
   - ~~Cheap first pass: silent frames are smaller packets.~~ Doesn't work:
     the pendant's packets are 35–57 bytes whatever is said (see
     ble-protocol.md, codec), so finding silence needs decoding.
3. **Never send silence.** It costs per minute, and Whisper-family models
   invent text on silence.
4. **Chunk** = one speech run, split at pauses ≥ 1–2 s, merged up to 1–2 min.
   One Ogg Opus file per chunk. The exporter already writes these byte-for-byte
   (`OggOpusWriter`), and OpenAI accepts Ogg, so nothing is converted.

## Storage: Neon Object Storage, not R2

- **Price doesn't matter at this size.** ~7.8 MB per audio hour (measured); even 8 h a day
  is ~22 GB a year, about $0.50 a month on Neon ($0.023/GB-month). R2 is a
  little cheaper (~$0.015/GB-month, no download fees).
- **Neon fits better:**
  - Same project as Postgres; Frankfurt region available.
  - Presigned upload URLs, so the phone never holds storage credentials.
  - **An upload can trigger a Neon Function**, and functions are long-running,
    which **replaces Railway**.
  - Free tier: 5 GB storage, 10 active + 400 waiting compute-hours and
    1M calls a month. A transcription worker mostly waits on the API (cheap
    waiting rate).
- **R2 wins only if many people download audio.** Not this app.
- **Caveats:** new product (third-party trackers date general availability to
  Sept 2026); a subset of the S3 API; may throttle (`503 SlowDown`), so the
  phone's uploader retries.

## Flow

> **As built (M2, 2026-12-05):** the server is the Vercel app in `web/`, not
> Neon Functions. The phone uploads pieces of ≤ ~10 min straight to
> `POST /api/v1/chunks` (well under Vercel's 4.5 MB limit, so no presigned
> URLs); audio goes to Neon Object Storage or, until that is set up, the
> database. Processing runs after requests, not on upload triggers or a
> nightly batch. Details: `web/README.md` "Phone sync" and decisions.md
> "M2: phone sync". The sketch below is the original plan.

```
Phone: speech chunk .ogg + start/end time      (local lossless day file always kept)
  → ask a Neon Function for an upload URL → upload to the Neon bucket (queued, retried)
  → the upload triggers a Neon Function:
       gpt-transcribe (cs, en + prompt) → chunks table in Postgres
       conversation closed (gap ≥ N min)? → Haiku: title / tags
  Nightly: Sonnet or Opus day summary (Batch API)
  Later: Vercel web UI reading Neon
```

- The OpenAI, Anthropic and storage keys live only in the function, never in
  the app.
- "Save online" can also mean an optional nightly upload of the whole day's
  Ogg as a backup.
- Sketch of tables: `chunks(id, day, start_ms, end_ms, object_key, transcript,
  asr_model, status)`, `conversations(id, start_ms, end_ms, title, summary)`,
  `days(day, summary)`.

## Open questions that M1 testing answers

- Does the pendant send only speech (live and backlog)? This decides between
  gap-based chunking and phone voice detection.
  - **Backlog: it looks like it.** The 2026-12-05 export holds 39 min 42 s
    recorded between June and December, and only 83 s of it are pauses of
    0.5 s or more (below −40 dB). The pendant stores speech; the silences are
    the gaps between its recordings. Live audio: still open.
  - Consequence: a long export is mostly speech with the gaps cut out, so one
    file can mix days. Transcribing per chunk with its start time (Flow above)
    keeps the times.
- How much audio a day actually arrives (cost estimate).

## Sources

OpenAI: [file transcription](https://developers.openai.com/api/docs/guides/speech-to-text),
[transcription workflows](https://developers.openai.com/api/docs/guides/transcription),
[gpt-transcribe](https://developers.openai.com/api/docs/models/gpt-transcribe),
[pricing](https://developers.openai.com/api/docs/pricing).
Claude: [models overview](https://platform.claude.com/docs/en/about-claude/models/overview).
Neon: [Object Storage](https://neon.com/docs/storage/overview),
[plans](https://neon.com/docs/introduction/plans),
[Functions](https://neon.com/docs/compute/functions/overview),
[upload triggers](https://neon.com/docs/compute/functions/triggers/object-storage).
