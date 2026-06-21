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

## Toolchain / SDK

- Pinned package versions (resolved): flutter_blue_plus 2.3.9,
  flutter_foreground_task 9.2.2, permission_handler 12.0.3, logger 2.7.0,
  path_provider 2.1.6. Flutter 3.44.2 / Dart 3.12.2.
- Android: `minSdk 26`, `compileSdk 35`, `targetSdk 35`.

## Verification status

- ✅ In-container: `flutter analyze` clean; `flutter test` green (19 tests for the
  stitcher + segmenter, incl. out-of-order backlog, reconnect-gap continuity,
  dedupe). The whole app compiles.
- ⛔ Device-dependent (must run on a real phone — BLE can't run in CI/emulator):
  M0 (connect→handshake→bytes-to-file) and M1 (screen-off survival, reconnect
  backlog merge, playback continuity).
