# Decisions log

Short notes on non-obvious choices (CLAUDE.md convention).

## M0/M1 scaffold

- **Flutter app lives under `app/`** (matches the MVP doc's repo layout), so
  `docs/` and `app/` are siblings at the repo root.
- **Verbatim protocol port.** `app/lib/ble/limitless_connection.dart` is Omi's
  `LimitlessDeviceConnection` lifted byte-for-byte (only the import block and the
  constructor changed). This protects the proven protobuf/Opus/flash-page parsing
  from transcription errors. The Omi-app types it referenced are satisfied by
  thin local shims: `device_connection.dart` (trimmed base), `ble_types.dart`
  (`BleAudioCodec`, etc.), `ble_constants.dart` (UUIDs), `ble_logging.dart`
  (`Logger`/`DebugLogManager` over the `logger` package).

- **flutter_blue_plus, not Omi's native transport.** Omi moved to a native
  Pigeon transport (see `docs/ble-protocol.md`). We keep CLAUDE.md's
  flutter_blue_plus choice and implement the `DeviceTransport` interface
  ourselves — pure Dart, no native code to maintain.

- **⚠️ flutter_blue_plus is dual-licensed (v2.x).** `connect()` now *requires* a
  `License` argument. We pass `License.nonprofit` (free for personal/nonprofit
  use). **Commercial distribution would require a paid `License.commercial`.**
  If that's a problem, pin flutter_blue_plus 1.x (last fully-free line) and adapt
  the few API calls, or budget for the commercial license.

- **Frame index = append-only JSONL sidecar (for now).** `index.jsonl` records
  `{offset, length, timestamp, source, session?, seq?}` per frame next to the
  raw `audio.bin`. Lossless and codegen-free. A SQLite/`drift` index can replace
  it later for query performance; deferred to avoid an unverifiable build_runner
  step in the current environment.

- **Opus decode deferred.** Capture stores raw Opus packets and never decodes, so
  `opus_dart`/`opus_flutter*` are added only at the M1 playback-test step. Note:
  Omi pins git forks (`mdmohsin7/opus_dart` ref `dev`, `mdmohsin7/opus_flutter`),
  a signal the pub.dev releases may need those forks on Android.

- **Foreground service type `connectedDevice`.** Correct Android 14+ type for
  "receiving data from a connected BLE device" (not `dataSync`/`microphone`).
  BLE + recording run in the main isolate; the service just holds the process
  alive with a persistent notification (`flutter_foreground_task`).

## M0/M1 review fixes (2026-12)

- **Frame identity is explicit (`AudioFrame.id`, `FrameFactory`).** The old
  dedupe key `session + in-page index` made every flash page after the first in
  a pendant session look like a duplicate (verified with a probe: 2 pages in,
  1 kept). Identity is now assigned by the producer and persisted in
  `index.jsonl`; `timestamp + content hash` is only a fallback for frames
  without an id. Live frames get a per-stream counter because identical silence
  frames can share a millisecond.
- **Release builds log.** `ble_logging.dart` uses `ProductionFilter`. The
  `logger` package's default `DevelopmentFilter` drops everything when asserts
  are off, which would leave `flutter run --release` silent on the phone.
- **Reconnect lives in our transport, not in Omi's class.**
  `FlutterBluePlusTransport` reconnects with exponential backoff
  (`ReconnectSupervisor`: 1 s → 30 s, unlimited, 15 s per attempt) and reports
  `connected` only after MTU, priority and service re-discovery. That's the
  signal Omi's verbatim `LimitlessDeviceConnection` already listens for to
  re-subscribe and re-send enable-data-stream. Direct connect attempts were
  chosen over Android `autoConnect` for faster reconnects. `autoConnect`
  (`mtu: null`) is a battery optimization to revisit after M1 if long absences
  drain the phone.
- **Nothing in RAM grows with recording length.** The controller no longer
  keeps a whole-session `FrameStitcher` (it held every frame's bytes just for a
  counter). The merged timeline is built from the stored index on demand.
  During a backlog download the controller also drains Omi's internal
  `_completedFlashPages` list every 2 s via `extractFramesWithSessionInfo()`,
  which Omi's own consumer does by polling. Those frames are already on disk via
  the page stream, so the drained copy is discarded. Omi's file is not edited.
- **APKs are built by GitHub Actions** (`.github/workflows/android.yml`,
  free for this public repo). The workflow builds debug and release APKs after
  analyze and test pass. Signing uses one stable key from repository secrets
  (`PENDALT_KEYSTORE*` env → `signingConfigs.stable`): Android refuses an update
  signed with a different key, and uninstalling would delete on-phone
  recordings. Without the secrets the build still works, with a throwaway key
  and a warning.

## M1 recording + playback test (2026-12)

- **One recording per local day** (`sessions/<yyyy-MM-dd>/`). Reconnects, app
  restarts and repeated Connect taps all reopen and append to the same
  `audio.bin`; nothing is ever split per connection. Conversations are cut
  later, over the merged timeline, by `ConversationSegmenter`.
- **Crash-safe writes.** Each frame goes straight to the OS (unbuffered
  `RandomAccessFile`), audio before its index line, so a crash can't leave an
  index line pointing at missing audio. `fsync` every 10 s and on close. On
  reopen, an index cut mid-line gets a newline so only that one line is lost.
  The reader skips and counts unusable lines and reports audio bytes with no
  index line. A failed write reaches that frame's caller (logged, shown as
  `WRITE ERROR` status) and does not block later frames (`SerialQueue`).
- **Playback test = Ogg Opus muxing, not decode→WAV.** CLAUDE.md suggested
  decoding with a Dart Opus package. Instead the stored packets are wrapped
  byte-for-byte into a standard `.ogg` (RFC 7845, pure Dart, ~150 lines):
  no native decoder dependency, an exact copy of what was captured, and Android
  plays Ogg Opus natively (`just_audio`). Decoding to PCM still happens, in the
  player. The same files will suit Soniox later. CI proves it end-to-end: the
  export of a recording split by a reconnect decodes (ffmpeg/libopus)
  sample-identical to the original stream. Pre-skip is 0 because the pendant's
  encoder delay is unknown (a few ms of warm-up are audible at most).
- **Gaps are reported, not filled.** A stretch with no audio (pendant off, out
  of range with no backlog) is skipped in the `.ogg` and listed in the report,
  rather than padded with hours of silence.
- **Continuity report** (`ContinuityStats`): gaps > 1 s; "unaccounted" = audio
  duration − (time span − gaps), ≈ 0 when intact, negative for dropped frames;
  backlog frames that fall inside live coverage (live merged across ≤ 250 ms
  BLE bursts); invalid Opus packets; damaged index lines; unindexed bytes.
- **Exports are windowed** (last 10 min / last hour / whole day). Only that
  window's frames are read, in coalesced ranges, and the export runs in a
  background isolate.
- **In-app log** (`CaptureLog`): the logger also writes the newest 1000 lines
  to memory and to `logs/capture-<day>.log` (synchronous writes, so the lines
  before a crash survive). Kept 7 days. Past 50 MB a day, only warnings and
  errors are written. Uncaught Flutter and async errors are logged. Every log
  starts with the build id (`--dart-define=PENDALT_BUILD=<sha>` from CI).
- **Live audio runs on a continuous clock** (`FrameFactory.liveBurst`, after the
  first device run showed ~1.5 s bursts). Frames that arrive in one event-loop
  turn form a burst. A burst is anchored to END at its arrival time (audio
  can't arrive before it was recorded), and each frame starts where the
  previous one ended (Opus TOC durations). The clock jumps forward only when a
  burst comes > 1 s later than expected (a real hole: reconnect, backlog
  download, lost audio) and **never moves back**, so live frames can't reorder
  or interleave among themselves. Smaller delays are BLE jitter and are
  absorbed. Delivery stats (burst sizes, lag, re-anchors) are logged every
  minute. The pendant's own page timestamp on real-time payloads would be
  better still (open question 2), but Omi's class doesn't expose it.
- ⚠️ **Index size.** `index.jsonl` is ~85 bytes per 20 ms frame, likely more
  than the Opus audio itself. Fine for M1. Before months of daily use, move it
  to a compact binary or SQLite index (CLAUDE.md's plan).

## M1 completion: automatic backlog offload, midnight rollover (2026-12)

- **The backlog is pulled automatically** after every connect and reconnect
  (`BacklogOffloader`; protocol details in `ble-protocol.md`). This is the M1
  "reconnect merges live + backlog" requirement without buttons. The pendant
  pauses live streaming during a download, so downloads run in rounds of at
  most 3 minutes with live in between.
- **ACK = freeing pages on the pendant, so it is guarded.** Omi's class makes
  clear that its consumer ACKs the highest delivered page index after
  processing. Without the ACK every download restarts at the oldest page, so a
  reconnect's backlog is never reached. The app ACKs only pages that are
  provably on the phone: a gap-free run of page indexes starting at the
  pendant's `oldest_flash_page`, fsynced, with no failed frame write since the
  round began. Anything unexpected stops ACKs and is logged, and the pendant
  keeps those pages. The rules are unit-tested with a scripted pendant (lost
  page, write failure, ACK that frees nothing, foreign page numbering, link
  loss, cancel, time limit).
- **Auto-offload is off by default** and needs a confirmation. Freed pages
  exist only on the phone. Until the signing secrets are set, every new CI
  build must be installed fresh, which deletes the app's data. The first
  offload also downloads months-old recordings from the pendant (June 2026 in
  the first run) that the user may want to keep. With the switch off, "Pull
  backlog" still downloads (one round, no ACK) and returns to live by itself.
- **Follow-up rounds stop when the waiting pages stop shrinking.** Pages the
  pendant stores during a download are fetched by the next round, but each
  round also records new pages. The last few are left for the next offload
  rather than looping.
- **No periodic offload while connected (yet).** If the pendant also stores
  audio while streaming live (open question 7), a periodic offload would
  record that audio twice. The storage status is logged every 15 minutes
  instead, to find out first.
- **Mode switches wait for a live-payload boundary.** Omi's `enableBatchMode`
  and `disableBatchMode` clear the fragment buffer. A live payload (~1.5 s of
  audio) caught half-reassembled would be dropped, so the app switches right
  after a live burst completes (or after 3 s without live audio).
- **Midnight rollover.** The first frame that arrives after local midnight
  switches the store to the new day (`RecordingStore.rollTo`). Every file
  operation (open, append, roll, close) now runs in the store's serial queue
  and looks up the open files when it runs, so frames appended before the
  switch land in the old day and frames after it in the new day, with none lost
  (tested without awaits between calls). If the new day can't be opened,
  recording continues in the old day and the switch is retried a minute later.

## M1 after the second device run (2026-12-05)

- **Saved pages are remembered across rounds.** On the device a download
  resumed at the page after the last one it had sent (20596), not at the
  oldest page (20536). The rule "first page = oldest page" then froze freeing.
  The offloader now keeps the set of page numbers that are provably saved
  (fsync done, no failed write since the previous check, checked every 2 s
  and once more after switching back to live) for the connection. The ACK
  covers the gap-free run from `oldest_flash_page` through that set. It is
  kept in memory only. After an app restart nothing is freed until the
  pendant sends those pages again, which a new connection does. Safety
  against renumbering: page numbers below the oldest page are dropped, and a
  saved number above the pendant's newest page clears the set.
- **A failed write only blocks its own check window.** Before, any failure
  stopped ACKs from that point in the round. Now the pages checked in a window
  with a failure are never counted as saved (the pendant keeps them and sends
  them again), and the ACK can't pass that hole. Freeing still stops for the
  rest of the round.
- **The continuity report splits small holes by cause** instead of a single
  "unaccounted" number: pauses between pendant sessions, holes under one
  20 ms frame (page clock), holes next to live audio, and holes of a frame or
  more inside one pendant session. Only the last can be lost audio. Applies to
  the run-2 "−6.8 s", which can't be judged without the split.
- **In-flight pages after the switch to live are only logged, not fixed.**
  Omi's verbatim class parses a page that completes after `disableBatchMode`
  as live audio (ble-protocol.md, open question 8). Nothing is lost. Fixing it
  means changing the order of the mode switch, so first the log has to show
  that it happens.

## M2: web backend (2026-12-05)

The user asked for the online part ahead of the M1 device sign-off. It is a
separate project in `web/` and changes nothing on the capture path.

- **Vercel + Neon Postgres + Drizzle.** Neon's HTTP driver: one HTTPS request
  per query and no connection pool to manage on Vercel. Tests run the same
  Drizzle code on PGlite (Postgres in memory), so they need no database.
- **Three env vars:** `DATABASE_URL`, `ADMIN_PASSWORD` and `APP_SECRET`.
  API keys are stored **in the database**, encrypted with AES-256-GCM. The
  encryption key comes from `APP_SECRET` (HKDF), and the user and provider are
  bound in as AAD. The admin can change keys without a redeploy. The cost:
  changing `APP_SECRET` makes the stored keys unreadable, and the admin says so.
- **Migrations are applied from the admin**, not at build time. A build doesn't
  write to the production database, and a failed migration shows up on the page
  instead of failing the deploy. They are bundled into the code
  (`migrations.generated.ts`) so a serverless function needn't read files. They
  use drizzle's own `__drizzle_migrations` table and hash, so `drizzle-kit
  migrate` gives the same result. Each migration and its record run in one
  transaction (Neon HTTP batch), so a failure leaves nothing half-applied.
- **One user now, more later.** Login is one password, and the session cookie
  holds a subject: `owner` today, a user id later. Every table has `user_id`.
  The owner row is created on first use, and a partial unique index allows
  only one. More users means a new login form, not a data migration.
- **Switchable models.** Transcription and summary providers sit behind small
  interfaces (`src/providers/`). The choice and model name live in
  `user_settings` and are changed on the Models page. Model names are free
  text, so a new model needs no deploy. Every summary is stored with its
  provider, model and instructions, so models can be compared on one
  transcript. Defaults: OpenAI `gpt-transcribe` and OpenAI `gpt-6.2-sol`
  (the user starts with OpenAI). Soniox is the choice for speaker labels.
- **Device tokens for the phone** (`pdt_…`, only the SHA-256 is stored, revocable).
  The admin shows them once as a **connection code** `https://<host>#pdt_…`
  (server address + token in one string to paste into the app).

## M2: phone sync, days and conversations (2026-12-05)

The user asked to link the app and the web: the app remembers one pendant,
knows which days have audio, uploads it, and shows the same day and
conversation summaries as the web. Processing is online only.

**Server (`web/src/lib/chunks.ts`, `processing.ts`, `days.ts`)**

- **The phone uploads short pieces straight to Vercel** (`POST /api/v1/chunks`,
  Ogg Opus, ≤ 4 MB, start/end times in the query). A piece is ≤ ~11 min
  (~1.4 MB), so the 4.5 MB body limit never matters and no presigned
  object-storage upload is needed.
- **Idempotent and self-correcting.** Same times + same bytes → `exists`. A
  piece that overlaps stored ones **replaces** them (audio, transcript and row):
  the phone's newest cut of a stretch of time is the truth. That is how late
  backlog and the live/backlog duplicate (below) are fixed on the server.
- **Audio storage is switchable**: Neon Object Storage (S3 API, signed with
  aws4fetch; credentials stored encrypted like the API keys, entered on the
  **Storage** page and tested before saving) or, until it is set up, base64 in
  Postgres. Each chunk records where its audio is.
- **Processing runs after responses** (`after()` in the device routes), under a
  per-user lease so runs never overlap, with a time budget; whatever is left
  continues on the next request. The phone's periodic `GET /api/v1/days` keeps
  it moving (Vercel Hobby has no frequent cron). Steps: transcribe pending
  chunks in time order, each with the end of the previous transcript as
  context → rebuild changed days into **conversations** (pause ≥ gap, default
  10 min, configurable) → summarize closed conversations → summarize days after
  local midnight (or on "Summarize now"). Content hashes skip repeat work;
  failures back off (2ⁿ min, 5 tries).
- **Days are in the user's time zone** (setting, default Europe/Prague). The
  app shows clock times in the phone's zone; they match while both are the same.
- **One view for both clients.** `listDays`/`getDay` build what the admin
  pages and the device API return, so the app shows the server's title and
  summary text as is (plain text with Markdown marks, like the web's
  `white-space: pre-wrap`). Nothing is summarized on the phone.

**App (`app/lib/sync/`, `app/lib/recording/pendant_link.dart`)**

- **Days by recording time, not by folder.** Storage folders are per *received*
  day (June backlog sits in December's folder). `DayCatalog` reads the folders'
  append-only `index.jsonl` incrementally (from a saved byte offset) into
  (local day, hour) buckets with a frame count, time range, index byte range
  and a version that goes up when audio for it arrives.
- **Cuts are local, so a day is processed an hour at a time.** Pieces end at a
  pause ≥ 2 min, and never cross the 10-minute grid lines of wall time: near
  each line the piece is cut at the largest pause in the minute before it. A
  cut depends only on audio within ~3 minutes of it, so (tested) cutting hour
  by hour gives exactly the pieces of cutting the whole day, memory stays at
  one hour of audio, and backlog arriving months later changes only the pieces
  around it. An earlier "max 5 min from the piece's start" rule shifted every
  later cut when audio was added early in a long stretch.
- **Live audio the backlog repeats is dropped before upload.** The pendant
  stores what it streams live (seen on the device), so after an offload the
  same moment exists twice with different clocks. Live frames within 2 s of a
  backlog frame are left out; the backlog copy (pendant clock, complete) is
  kept. Live pieces go up first (minutes after the speech), and are replaced
  by the server when the backlog for that time arrives. Clock drift beyond 2 s
  would leave a few seconds doubled at the edges.
- **Neighbouring pieces never overlap in time** (an end is capped at the next
  piece's start): the server's overlap-replaces rule would otherwise make
  neighbours delete each other.
- **A piece goes up once it ended ≥ 3 min ago** (live audio can't change it
  any more). The ledger (`sync/state.json`) mirrors the server's rule (an
  upload drops overlapping keys) and remembers each hour's catalog versions, so
  an unchanged hour is not even read. Losing it costs only re-sending (the
  server answers `exists`). A new server starts it over; the same server with
  a new token keeps it.
- **Uploads wait while a backlog download runs** (that audio lands in the same
  hours, and BLE gets the phone's attention). A pass runs every 5 min, uploads
  newest day first for up to 4 minutes, then continues 15 s later. Pieces the
  server refuses (400/413) are logged and skipped for good; network errors stop
  the pass.
- **One remembered pendant.** The first successful connect saves it in
  `settings.json`; on start the app connects to it, retrying every 30 s → 2 min
  until it answers. Disconnect stops that until the next Connect; Forget clears
  it. The controller now lives for the app (recording continues whichever tab
  is open).
- **Product UI starts here, minimal:** tabs Days | Pendant (the M0/M1 harness)
  | Settings (connection code, sync status). Day detail = server day summary,
  conversations with summaries and expandable transcripts, "Summarize now".
- **`INTERNET` permission** added to the main manifest (debug builds had it
  implicitly; release builds would have failed every request).

## M2: first phone sync run, logs in the database (2026-12-06)

The first sync on the phone failed every upload with Neon Object Storage's
`501 NotImplemented` ("a header you provided implies functionality that is
not implemented"), and entering the connection code showed a red error screen.

- **S3 uploads go out with a Content-Length.** `s3AudioStore` passed the
  aws4fetch-signed `Request` to `fetch`. On Vercel, Next.js's patched fetch
  rebuilds a `Request` from its body *stream*, which undici sends as
  `Transfer-Encoding: chunked`, and Neon refuses that. Now only the headers are
  signed (S3 payloads are `UNSIGNED-PAYLOAD` anyway) and the bytes are passed
  to `fetch(url, {method, headers, body: Uint8Array, cache: "no-store"})`; the
  test asserts a byte body and a plain URL. (The Storage page's small test
  object apparently got through; chunk uploads did not.)
- **The connection-code dialog owns its text field.** `showDialog` returns
  before the route's exit animation ends, and the field still used the
  controller the caller had just disposed (`'_dependents.isEmpty': is not
  true`). The dialog is now a widget that disposes its own controller; a widget
  test reproduces the old failure.
- **Logs go to the database** so problems can be read in one place (web admin
  → **Logs**, or SQL on `logs`), without asking for phone logs:
  - Server: failed device requests, processing failures (transcription,
    conversation and day summaries, with the chunk/conversation and attempt),
    processing run reports, failed admin actions, and replaced audio that could
    not be deleted. Still on the console (Vercel's logs) too.
  - Phone: info, warning and error lines (debug stays in the phone's log file)
    wait in `sync/log-outbox.json` (at most 2000; past that the oldest go and the
    next send says how many) and go to `POST /api/v1/logs` after every sync pass
    and 30 s after an error line, with the build and OS. Sending logs never fails
    a sync, and the outbox never logs through the logger (its lines would come
    back to it).
  - Entries are kept 30 days; one table with `source` = server | app, `level`,
    `at`, `message`, `context` (stack, ids, app build) and the device.

## M2: second phone run, progress, Soniox prep (2026-12-06)

Read from the `logs` table: uploads to object storage now work, and the first
day went through transcription, conversations and the day summary. The user
asked for visible progress when testing, and whether Soniox (speaker labels)
is ready.

- **"Sync now" sends audio that is seconds old.** Timer passes still wait
  until a piece ended 3 minutes ago; the buttons (Sync now, pull to refresh)
  use 15 s. A piece that grows afterwards gets a new key that overlaps the old
  one, and the server replaces it (one extra transcription at most). A "Sync
  now" made while a backlog download runs stays pending and checks every 15 s.
- **Progress.** A pass reports 0–1 over the hours it checks (and the pieces
  within an hour): Days shows it under the title with a bar, Settings in the
  sync card. The day list carries transcription progress per day
  (`chunks: {total, transcribed, pending, failed}`), shown as "Transcribing
  40 %" in the app and the admin. After uploads or a Sync now, the app fetches
  the day list every 30 s for 10 minutes while a day is transcribing or
  summarizing, so the percentages move without pressing anything.
- **Soniox is ready to switch to:** API key on API keys, provider and model on
  Models (speaker labels on by default). Transcripts then read "Speaker 1: …"
  per line. Speaker numbers start again in each piece (~10 min), so the
  conversation prompt now says so. **Days → a day → Transcribe again** redoes a
  day's transcripts with the current settings (and then its conversations and
  summaries), to compare providers on the same audio.
- **Log noise.** Omi's info-level `event:` lines (871 diagnostic-page lines
  in one 8-minute offload) stay in the phone's file; "no live audio" is logged
  at the start of a quiet stretch and every 15 minutes, not every minute, and
  only while connected; the 15-minute storage check is skipped while the
  pendant is away (it logged "device is not connected" errors).
- **Found, not fixed: the pendant resumes downloads across connections**
  (ble-protocol.md, open question 1). Nothing has been freed since; offloads
  get longer. Waiting on a device check before deciding.

## M2: stuck pendant pages, button marks, pendant guide (2026-12-06)

The user asked whether the pendant's memory is being freed now (it is not)
and approved a button to free the pages the pendant never sends. They also
asked whether the app can see a short press of the pendant's button, and for a
guide to the pendant in the app.

- **Freeing the pages the pendant never sends needs the person's yes, each
  time.** Audio is sacred, so the offloader still frees only pages provably on
  the phone. When a download resumes past pages the phone lacks, it reports
  the gap (`ResumeGap`); the Pendant tab shows a card with the page range and
  when the first sent page was recorded (the stuck audio is older), and **Free
  these pages…** asks first. The approval covers exactly that range, only
  while the pendant holds it, and it is dropped if the pendant's numbering
  changes. It survives reconnects until the pages are freed, not app restarts.
  No automatic rule (such as "after N identical resumes"): that would delete
  audio silently.
- **Pages saved earlier in a link can be freed before a round's first page
  arrives.** Once a round's page numbers matched the storage status, later
  rounds on the same link may ACK right away (the approval above usually has
  nothing new to download). A link loss requires a matching page again.
- **Button presses are read next to Omi's class, not in it.** Omi's
  connection keeps only double presses. Instead of editing the verbatim file,
  the app listens to the same RX notifications through flutter_blue_plus's
  global event stream (no second `setNotifyValue`, survives reconnects) and
  parses them with a copy of Omi's parser that keeps every event. Presses are
  logged (so they reach admin → Logs) and kept as marks per day; sending them
  to the server, where the summary can treat a marked moment as important,
  waits until the device shows that presses arrive.
- **The pendant guide is in Czech**, unlike the rest of the UI, because it is
  reading material for the person using it. It is written only from sources:
  Limitless's help center is offline since the service ended (its LED table is
  quoted from search results), so it relies on memsist.com's manual written
  from it and Omi's help pages, and says where they disagree (whether a
  2-second hold switches the pendant or only the recording). It says what the
  app cannot do (restart from the phone: the command is unknown).
- **The Pendant tab scrolls as a whole**: the new card no longer fit a phone
  screen with the scan results under a fixed column.

## M2: the database is woken only with a reason (2026-12-08)

The user pays Neon for the time the compute is awake and asked that nothing be
used when there is nothing new. Neon's consumption showed 900 CU-seconds in
nearly every hour from 2026-12-06 09:00 to 2026-12-08 08:37 UTC, nights
included: 0.25 CU never suspended. Cause: the app synced every 5 minutes and
every sync called `GET /api/v1/days`, which read the database and started a
processing run (lease write, about six selects, lease delete). Neon suspends
after 5 idle minutes (fixed on the Launch plan), so a call every 5 minutes kept
it awake around the clock.

- **The server says when it next has work.** `GET /api/v1/days` returns
  `nextCheckAt` (epoch ms or null) from `nextWorkAt()`: now if a run would do
  something (new chunks, a changed day, a retry that came due, a closed
  conversation, a finished day), else the earliest later moment (a
  conversation closing a gap after its end, a retry, the local midnight that
  ends a day whose conversations are summarized), else null. Each processing
  step is now a plan (due now / due later) plus the work. The run and
  `nextWorkAt()` read the same plans, so the phone is never sent back for
  work a run would not do (e.g. something that failed 5 times).
- **Runs start only when there is work**: `GET /days` starts one only when
  something is due, and `POST /chunks` only for new audio (not a retried upload).
- **The app calls only with a reason**: audio to upload, the buttons, a day
  summary asked for, or the server's time. Passes still run every 5 minutes on
  the phone (cutting and settling audio); with nothing new they make no request.
  While the server says it is working, the app fetches again after 2 minutes to
  show the result and learn the next time. That gap doubles (up to an hour)
  while the list shows no progress, so stuck work cannot keep the database
  awake. After "Sync now" or a summary request it still polls every 30 s for
  up to 10 minutes while the server works. Background uploads no longer start
  that close polling. An older server without `nextCheckAt` is asked every
  pass, as before.
- **Log lines ride along** with calls made anyway. Error lines still go on
  their own (30 s after), but at most every 30 minutes: a pendant out of
  reach logs a connect error on every retry. The outbox also flushes at 1000
  waiting lines (its cap is 2000).
- Expected effect: with nothing recorded (nights, pendant off or silent) the
  database stays asleep, apart from one wake around midnight for the day
  summary and a follow-up to fetch it. Days with speech still wake it while
  audio is uploaded and processed. Each wake costs at least the 5 idle
  minutes Neon waits before suspending.

## Toolchain / SDK

- Pinned package versions (resolved): flutter_blue_plus 2.3.9,
  flutter_foreground_task 9.2.2, permission_handler 12.0.3, logger 2.7.0,
  path_provider 2.1.6, just_audio 0.10.6 (MIT; playback test), share_plus 13.3.1
  (BSD-3; share exports and logs), http 1.6 (BSD-3; M2 upload). Flutter 3.44.2 / Dart 3.12.2.
- Android: `minSdk 26`, `compileSdk 36` (required by flutter_blue_plus_android and shared_preferences_android), `targetSdk 35`.
- ⚠️ Flutter warns that `flutter_foreground_task` 9.2.2 still applies the Kotlin
  Gradle Plugin, and that future Flutter versions will refuse to build such
  plugins. It builds today; upgrade the plugin (or pin Flutter) before bumping
  Flutter past 3.44.

## Verification status

- ✅ In-container (database woken only with a reason, 2026-12-08): `flutter test`
  green (172 tests), adding: no request on a pass with nothing new, the button
  always asks, the server's time is kept (not before, then once), follow-ups
  slow down while nothing changes and stop when nothing waits, older servers
  are asked every pass, log lines wait for a call, error lines rate-limited, a
  summary request is followed. Web: 52 tests (`nextWorkAt` through a whole
  day: new audio, open conversation, closing, midnight, done; retries; work
  that gave up is not due; "summarize now"; local midnight across DST), lint,
  types, build. Not yet on the phone: Neon's hourly consumption with the new app.

- ✅ In-container (stuck pages, button, guide, 2026-12-06): `flutter test`
  green (167 tests), adding the resume gap (reported with its range and time;
  freed only once approved, on a new connection and on the same link; only
  its own range; dropped when the numbering changes; nothing before a page
  after a link loss), the button parser (all events, other messages, 20 000
  random packets never throw), marks per day, and the Pendant tab and guide
  laid out on a phone screen. Not yet on the device: freeing 20536..20595,
  and whether button presses arrive.

- ✅ On the real pendant (2026-12-05): connect, handshake, live + backlog audio,
  0 invalid Opus packets. ACK frees pages, and the whole backlog (June to
  December) downloaded intact. See "Observed on the real device" in
  ble-protocol.md.
- ✅ In-container (M2 progress, 2026-12-06): `flutter test` green (153
  tests): Sync now sends fresh audio while the timer waits, progress values,
  polling while the server transcribes, Omi events kept off the server. Web:
  47 tests (day progress, transcribe a day again), lint, types, build.
- ✅ In-container (M2 first phone run, 2026-12-06): `flutter test` green
  (151 tests), adding the log outbox (levels, cap, batches, restart, lines
  logged during a send), log sending in sync passes, and the connection-code
  dialog (fails on the old code with `_dependents.isEmpty`). Web: 46 tests
  (S3 byte body, logs table, app log batches, retention, processing failures
  logged), lint, types, build.
- ✅ In-container (M2 sync): `flutter test` green (145 tests), adding the
  chunker (hour-by-hour = whole day, live/backlog duplicates, no overlaps,
  late audio changes only nearby pieces), day catalog, ledger, connection code,
  sync passes against a fake server with the real replace rule, and the Days
  screens. Web: 41 tests, lint, types, build.
- ✅ In-container (M1): `flutter analyze` clean; `flutter test` green (117 tests):
  stitcher, segmenter, frame factory (multi-page backlog), store (resume,
  crash-damaged index, concurrent appends, midnight rollover), Ogg writer (CRC,
  lacing, round-trip), exporter + continuity report, ffmpeg decode equality,
  reconnect backoff, backlog offload + ACK rules (incl. a download that
  resumes mid-connection), settings, release-mode
  logging, log file. The release APK builds.
- ⛔ Device-dependent (real phone; BLE can't run in CI/emulator): M0 and M1 —
  follow `docs/device-testing.md`.
