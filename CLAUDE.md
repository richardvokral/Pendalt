# CLAUDE.md — Pendant Lifelog (Flutter app)

> Persistent guardrails for Claude Code. Read this fully before acting in this repo.

---

## ⛔ CURRENT FOCUS: M0 → M1 ONLY

We are building **BLE capture + on-device continuous recording**. Nothing else.

- **Do NOT** build UI screens, navigation, or theming yet.
- **Do NOT** build the backend, upload client, Soniox, or Claude integration yet.
- If a request or your own plan drifts toward UI/backend, **stop and refocus on capture.**

| Phase | Done when |
|---|---|
| **M0** | App connects to the pendant, runs the init handshake, subscribes to the audio characteristic, and writes received audio bytes to a file on the device. Codec identified. |
| **M1** | Continuous, timestamped recording that merges live audio **and** post-reconnect backlog into one timeline. Foreground service keeps it alive with the screen off. A playback test confirms audio is intact and **not fragmented**. |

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
8. **Stay in phase.** No backend calls, no UI polish, until M0–M1 are done.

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

Source repo: `BasedHardware/omi`, the `app/` Flutter project. Paths below are from Omi's crash traces — **confirm against the live repo, they may move.**

| File | Take this |
|---|---|
| `lib/.../devices/transports/ble_transport.dart` | `BleTransport` — low-level read/write/notify over flutter_blue_plus. |
| `lib/.../devices/limitless_connection.dart` | **Most important.** `LimitlessDeviceConnection` — `connect()`, `_initialize()` (the handshake that starts the audio stream), the audio characteristic subscription, and the **codec/framing**. |
| `lib/.../devices/custom_connection.dart` | `CustomDeviceConnection` — `_sendCommand`, battery read, keepalive patterns. |
| `lib/.../devices/devices.dart` | `DeviceService` — `discover`, `ensureConnection`, `_connectToDevice`. |
| `lib/.../device_provider.dart` | `DeviceProvider` — scan/connect lifecycle, periodic reconnect. |

- **BLE library: `flutter_blue_plus`** (what Omi uses). Do not swap it — that loses the drop-in benefit. **Pin a specific version** in `pubspec.yaml`.
- Reading these answers the four unknowns: (a) UUIDs, (b) handshake byte sequence, (c) audio codec + frame format, (d) how backlog arrives on reconnect and how timestamps are carried.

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
```

---

## Project structure

```
lib/
├── ble/            # ← Omi's transport + limitless_connection (attributed). Connect, handshake, subscribe.
├── recording/      # continuous append-only store, SQLite index, timestamp stitching, segmenter
├── sync/           # STUB this phase
├── api/            # STUB this phase
├── ui/             # STUB this phase — a single debug screen is fine (status, byte counter, record toggle)
└── main.dart
docs/
├── ble-protocol.md # write the discovered UUIDs / handshake / codec / backlog mechanics here
└── decisions.md    # short log of non-obvious choices
```

A minimal **debug screen** (connection state, battery, bytes-received counter, start/stop, "play last session") is allowed in M0–M1 — it's a test harness, not the product UI.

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
