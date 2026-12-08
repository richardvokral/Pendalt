# CLAUDE.md — Pendant Lifelog (Flutter app)

> Persistent guardrails for Claude Code. Read this fully before acting in this repo.

---

## ⛔ CURRENT FOCUS: M1 device sign-off + M2 app ↔ web sync on the phone

M0 is done on the real pendant. M1 is built and waits on the on-phone checks
(`docs/device-testing.md`). **M2** (by the user's request, 2026-12-05): the
online part in `web/` (Next.js on Vercel + Neon Postgres via Drizzle) and the
app's sync with it are built; they wait on the on-phone check (section 5).

- **Flutter app:** remembers one pendant (auto-connect), lists days by
  recording time, uploads settled pieces of audio (`lib/sync/`) and shows the
  server's day and conversation summaries. Tabs: Days | Pendant (the M0/M1
  harness) | Settings. Keep the UI minimal; **all processing is on the server**
  and the app shows the server's text unchanged (identical to the web).
- **Uploads never touch capture:** they only read the store; the capture path
  stays append-only and lossless. Pieces are cut locally (see decisions.md
  "M2: phone sync"); the server replaces chunks whose times overlap a new one.
- **web/:** admin (migrations, API keys, models, days, storage, playground,
  devices, logs), device API (`/api/v1/chunks`, `/days`, `/days/<day>`,
  `/days/<day>/summarize`, `/logs`, `/ping`), background processing after responses.
- **Logs:** server errors and the phone's info/warning/error lines land in the
  `logs` table (admin → Logs). Read them there (or SQL) before asking the user
  for a phone log.
  Keep env vars to the three in `web/README.md`; API and storage keys live
  encrypted in the database, not in env vars.
- **One user now, never block more:** every table has `user_id`, and all queries
  are scoped by it.
- **Database cost:** Neon bills the time its compute is awake (it suspends
  after 5 idle minutes). The app calls the server only with a reason: audio to
  upload, the buttons, or the server's `nextCheckAt` (see decisions.md "the
  database is woken only with a reason"). Don't add periodic requests or
  queries that run with nothing new.

| Phase | Done when |
|---|---|
| **M0** ✅ | App connects to the pendant, runs the init handshake, subscribes to the audio characteristic, and writes received audio bytes to a file on the device. Codec identified. |
| **M1** | Continuous, timestamped recording that merges live audio **and** post-reconnect backlog into one timeline. Foreground service keeps it alive with the screen off. A playback test confirms audio is intact and **not fragmented**. |
| **M2** | Web backend on Vercel + Neon: admin, switchable transcription/summary models, playground. Phone upload → storage → background transcription → conversations → day summaries, shown identically in the app and on the web (built; on-phone check pending). |

If M0 reveals the audio is encrypted/unreadable or the handshake can't be reproduced → **stop and flag to the human.** The whole project gates on M0.

---

## Mission (context, not current work)

Revive a discontinued Limitless Pendant. Reuse **only** Omi's Bluetooth layer to talk to the device; record all audio **continuously on the phone** (this is what fixes Omi's habit of splitting recordings into chunks after every reconnect). Later phases add Czech transcription (Soniox) and Claude summaries. Right now: capture audio reliably and losslessly.

---

## Golden rules (non-negotiable)

1. **Never invent BLE details.** Service/characteristic UUIDs, codec parameters, and handshake bytes must be **discovered** — by reading the reused Omi source, or by logging the live device. If a value is unknown, say so and stop. **Do not guess or hardcode placeholder UUIDs.**
2. **Audio is sacred.** Capture is append-only and lossless. Never drop frames, never silently swallow a BLE error, never lose bytes to an exception.
3. **Reconnect ≠ new conversation.** Backlog the pendant offloads after a reconnect is merged into the **existing** timeline by timestamp. This is the entire reason this app exists — do not replicate Omi's per-chunk splitting.
4. **Keep attribution.** Any file or logic reused from Omi keeps its MIT license header / attribution.
5. **Serialize BLE operations.** Android GATT does one operation at a time. Never issue concurrent reads/writes (see gotchas) — queue them.
6. **Log everything on the BLE/recording path.** No empty `catch` blocks. Surface and log every error with context.
7. **Verify against the real device, not assumptions.** When you learn the actual protocol, record it in `docs/ble-protocol.md`.
8. **Stay in phase.** The app talks to the backend only through `lib/api/pendalt_api.dart` (device token), and gets no UI polish beyond what the task asks; the backend lives in `web/` (M2).

---

## Architecture (condensed)

```
Pendant ──BLE (live + backlog offload)──▶ BLE manager (from Omi)
                                              │
                                              ▼
                                   Continuous local recording
                                   (append + stitch by timestamp)   ← the chunking fix
                                              │
                                  [LATER] segment → upload → Soniox(cs) → Claude → UI
```

For this phase, only the first two boxes matter.

---

## BLE reuse map (Omi — MIT licensed)

Source repo: `BasedHardware/omi`, the `app/` Flutter project. **Verified against the live repo (2026-06).** The four unknowns are now discovered — see `docs/ble-protocol.md`.

> ⚠️ **Correction:** the old claim *"Omi uses flutter_blue_plus"* is **wrong**.
> Omi now uses a **native BLE transport via Pigeon** (no flutter_blue_plus in its
> pubspec). Its protocol class depends only on a small `DeviceTransport`
> interface, so we lift the protocol **verbatim** and supply our **own**
> flutter_blue_plus transport. flutter_blue_plus is *our* choice, not Omi's.

| Omi file (real path) | What we did |
|---|---|
| `app/lib/services/devices/limitless_connection.dart` | **Most important.** Lifted **verbatim** → `app/lib/ble/limitless_connection.dart` (handshake, Opus framing, flash-page/backlog parsing). |
| `app/lib/services/devices/models.dart` | UUID constants → `app/lib/ble/ble_constants.dart`. |
| `app/lib/services/devices/transports/device_transport.dart` | Interface kept verbatim → `app/lib/ble/device_transport.dart`. |
| `app/lib/services/devices/device_connection.dart` | Trimmed to a shim base → `app/lib/ble/device_connection.dart`. |
| `app/lib/services/devices/transports/native_ble_transport.dart` | **Not reused** (native/Pigeon). Replaced by our `app/lib/ble/flutter_blue_plus_transport.dart`. |
| `limitless_connection.dart` → `_tryParseButtonStatus` | Copied (attributed) → `app/lib/ble/button_events.dart`, keeping every button event (the verbatim class drops all but double presses); runs on the same notifications next to it. |

- **BLE library: `flutter_blue_plus`** (our choice; pinned `2.3.9`). ⚠️ v2.x is
  **dual-licensed** — `connect()` requires a `License`; we use `License.nonprofit`.
  Commercial use needs a paid license (see `docs/decisions.md`).
- Discovered answers (full detail in `docs/ble-protocol.md`): (a) UUIDs
  `632de001/002/003`; (b) handshake = time-sync then enable-data-stream writes to
  TX; (c) Opus `opusFS320`, 16 kHz, 20 ms frames; (d) backlog = `enableBatchMode`
  flash-page download, each page timestamped (the stitch key). Pendant requires bonding.

---

## Android BLE gotchas (read before touching BLE)

These are the things that waste days if missed:

- **Physical device required.** BLE does not work on the Android emulator. Test on a real phone.
- **Permissions:** Android 12+ (API 31+) needs runtime `BLUETOOTH_SCAN` and `BLUETOOTH_CONNECT`. Add `android:usesPermissionFlags="neverForLocation"` to the SCAN permission to avoid pulling in location. Android < 12 needs location permission to scan. `minSdkVersion 21`.
- **Serialize GATT ops.** Concurrent writes throw `ERROR_GATT_WRITE_REQUEST_BUSY` / time out (this is exactly what crashes Omi). Use a queue; await each op before the next.
- **Stop scanning before connecting.** Some phones fail to connect while a scan is active.
- **Request a larger MTU** after connect (e.g. `requestMtu(512)`); default ~23 bytes (20 usable) will bottleneck audio.
- **Request high connection priority** during audio streaming (Android `requestConnectionPriority` / `ConnectionPriority.high`) for throughput.
- **Enable notifications properly:** `setNotifyValue(true)` (writes the CCCD `0x2902` descriptor under the hood); then listen to the value stream. Confirm the characteristic actually supports `notify`.
- **Bonding/pairing:** check whether the pendant requires bonding before the audio characteristic is readable.
- **Handle disconnects explicitly:** listen to `connectionState`, reconnect with backoff, and expect a **backlog dump** right after reconnect.
- **Background execution:** an always-on pendant needs an Android **foreground service** with a persistent notification, plus a battery-optimization exemption. Cancel all stream subscriptions on dispose.
- Turn on flutter_blue_plus verbose logging while developing; use `adb logcat` for native-layer GATT errors.

---

## Recording & buffering rules

- **One append-only file per session** (or per day), storing frames **exactly as received** — lossless. Decoding happens later, never at capture time.
- **Index in SQLite** (`drift` or `sqflite`): session id, byte offsets, per-frame/segment timestamps, source (`live` | `backlog`).
- **Merge backlog by timestamp.** Backlog frames may arrive out of order relative to the live timeline — place them by their timestamps, do not append blindly.
- **Conversation segmentation** = silence-gap / time-gap rule, **configurable**, applied over the merged timeline. Don't hardcode thresholds; don't split on reconnect.
- **Playback verification (M1):** decode the stored audio to PCM/WAV and play a session end-to-end to prove continuity. This is a test, not a product feature yet.

---

## Codec handling

- Most likely **Opus** (Omi's codec list + BLE bandwidth), but **confirm from `limitless_connection.dart` before writing any decode code.**
- If Opus: use a Dart Opus package (e.g. `opus_dart` / `flutter_opus`) to decode → PCM for the playback test; store raw Opus packets for lossless capture (wrap in Ogg later if needed).
- If it turns out to be raw PCM or a custom frame format, document the framing in `docs/ble-protocol.md` and write a matching parser.

---

## Commands

```bash
flutter pub get
flutter run --release            # real device; BLE needs a physical phone
flutter build apk --release
adb logcat | grep -iE "ble|gatt|bluetooth"   # native BLE debugging
flutter test                     # unit tests (stitching/segmentation logic)

# web/ (backend)
cd web && npm test && npm run lint && npm run typecheck
cd web && npm run db:generate    # after changing src/db/schema.ts; commit drizzle/ + migrations.generated.ts
```

No Android Studio needed: `.github/workflows/android.yml` runs analyze + tests and
builds signed debug/release APKs on every push to `main` (download + signing
setup: `app/README.md`). `.github/workflows/web.yml` checks `web/` (lint, types,
tests, migrations in sync, build); Vercel deploys it.

---

## Project structure

```
lib/
├── ble/            # ← Omi's transport + limitless_connection (attributed). Connect, handshake, subscribe.
├── recording/      # continuous append-only store, SQLite index, timestamp stitching, segmenter
├── sync/           # M2: day catalog, local cutting, upload ledger, sync service, server day models
├── api/            # M2: device API client + connection code (ServerLink)
├── ui/             # tabs: Days (server summaries), Pendant (M0/M1 debug harness + pendant guide), Settings
├── app_services.dart # app-wide controller, remembered pendant, sync
└── main.dart
web/                # M2: Next.js (Vercel) + Drizzle (Neon). Admin, providers, API. See web/README.md
docs/
├── ble-protocol.md # write the discovered UUIDs / handshake / codec / backlog mechanics here
├── decisions.md    # short log of non-obvious choices
├── device-testing.md # M0/M1 on-phone test checklist (export/play/share, no adb)
└── asr-plan.md     # transcription/summary/storage plan (providers + admin built in web/)
```

The Pendant tab is still the M0/M1 **debug harness** (connection state, battery, counters, backlog, export & check). The Days and Settings tabs are the minimal M2 product UI.

---

## Conventions

- Effective Dart style; sound null safety; explicit, typed errors (no bare `catch (e)` that drops the error).
- Structured logging via a `logger` package on the BLE/recording path; no stray `print` in the capture pipeline.
- Small, testable units. **Unit-test the stitching/segmentation logic** with synthetic timestamped frames (including out-of-order backlog and reconnect gaps) — this is the logic most likely to regress.

---

## Git workflow

- **Always commit to `main`.** Commit and push all work directly to the `main` branch. Do not create or push to feature branches for this project.
- Commit messages reference the milestone (e.g. `M1: merge backlog frames by timestamp`).

---

## Definition of done

**M0:** On a real phone, the app scans, connects, completes the handshake, subscribes to audio, and writes a growing file of audio bytes. `docs/ble-protocol.md` records the real UUIDs, handshake, and codec.

**M1:** Continuous recording survives screen-off (foreground service) and a BLE reconnect, merging live + backlog into one file. A full-session playback is continuous and un-fragmented. Stitching logic has unit tests.

---

## When to stop and ask the human

- The audio characteristic returns encrypted or unintelligible data after a correct handshake.
- The init handshake in the Omi source can't be reproduced against your device.
- Notifications never fire despite the characteristic advertising `notify` — dump the full service/characteristic table and ask.
- Anything that would require guessing a UUID, codec, or handshake byte to proceed.
