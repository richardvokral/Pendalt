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
  `_completedFlashPages` list every 5 s via `extractFramesWithSessionInfo()`,
  which Omi's own consumer does by polling. Those frames are already on disk via
  the page stream, so the drained copy is discarded. Omi's file is not edited.
- **APKs are built by GitHub Actions** (`.github/workflows/android.yml`,
  free for this public repo). The workflow builds debug and release APKs after
  analyze and test pass. Signing uses one stable key from repository secrets
  (`PENDALT_KEYSTORE*` env → `signingConfigs.stable`): Android refuses an update
  signed with a different key, and uninstalling would delete on-phone
  recordings. Without the secrets the build still works, with a throwaway key
  and a warning.

## Toolchain / SDK

- Pinned package versions (resolved): flutter_blue_plus 2.3.9,
  flutter_foreground_task 9.2.2, permission_handler 12.0.3, logger 2.7.0,
  path_provider 2.1.6. Flutter 3.44.2 / Dart 3.12.2.
- Android: `minSdk 26`, `compileSdk 36` (required by flutter_blue_plus_android and shared_preferences_android), `targetSdk 35`.
- ⚠️ Flutter warns that `flutter_foreground_task` 9.2.2 still applies the Kotlin
  Gradle Plugin, and that future Flutter versions will refuse to build such
  plugins. It builds today; upgrade the plugin (or pin Flutter) before bumping
  Flutter past 3.44.

## Verification status

- ✅ In-container: `flutter analyze` clean; `flutter test` green (stitcher,
  segmenter, frame factory incl. multi-page backlog, store round-trip, reconnect
  backoff, release-mode logging). The whole app compiles.
- ⛔ Device-dependent (must run on a real phone — BLE can't run in CI/emulator):
  M0 (connect→handshake→bytes-to-file) and M1 (screen-off survival, reconnect
  backlog merge, playback continuity).
