# Limitless Pendant — BLE protocol (discovered)

> Source of truth for the discovered protocol. Everything here was extracted
> from the reused Omi source (`BasedHardware/omi`, MIT) — **not guessed**
> (CLAUDE.md golden rule #1). Items marked ⚠️ are unverified against a physical
> device and must be confirmed during the M0 spike.

## Transport reality (important correction)

The MVP doc and the original CLAUDE.md say *"Omi uses flutter_blue_plus."*
**This is no longer true.** Omi's current `app/pubspec.yaml` has **no
flutter_blue_plus**; it uses a **native BLE transport via Pigeon**
(`pigeon: ^26.0.1`, `services/devices/transports/native_ble_transport.dart`,
native Kotlin/Swift).

What we reuse, and how:
- Omi's protocol class `LimitlessDeviceConnection` depends only on a small
  abstract `DeviceTransport` interface (10 methods), **not** on the native code.
- We lifted that protocol class **verbatim** (`app/lib/ble/limitless_connection.dart`)
  and wrote our **own** `DeviceTransport` on flutter_blue_plus
  (`app/lib/ble/flutter_blue_plus_transport.dart`).
- MTU, connection priority, notify (CCCD) and bonding — done in Omi's native
  layer, absent from the interface — are implemented in our transport.

## GATT identifiers

| Role | UUID |
|---|---|
| Limitless service | `632de001-604c-446b-a80f-7963e950f3fb` |
| TX (write, phone→pendant, commands) | `632de002-604c-446b-a80f-7963e950f3fb` |
| RX (notify, pendant→phone, audio+status) | `632de003-604c-446b-a80f-7963e950f3fb` |
| Battery service | `0000180f-0000-1000-8000-00805f9b34fb` |
| Battery level | `00002a19-0000-1000-8000-00805f9b34fb` |

**Bonding:** Omi creates the Limitless transport with `requiresBond: true`, i.e.
the pendant requires a bonded/encrypted link. Our transport calls `createBond()`
on connect (Android).

## Connection + handshake

`LimitlessDeviceConnection.connect()`:
1. `transport.connect()` (+ bond, MTU 512, connection priority high in our transport)
2. wait 1 s
3. subscribe to RX (`setNotifyValue(true)` on `632de003`)
4. wait 1 s
5. `_initialize()`:
   - write **time-sync** command to TX: `_encodeSetCurrentTime(nowMs)`
   - wait 1 s
   - write **enable-data-stream** command to TX: `_encodeEnableDataStream()`
6. install a reconnect listener → on BT reconnect re-sends enable-data-stream.

All commands are protobuf-style, wrapped by `_encodeBleWrapper` (fields:
1=messageIndex, 2=0, 3=1, 4=payload) + a request-metadata message (field 30).
Varint encoding is standard LEB128. (See the verbatim encoders in
`limitless_connection.dart`.)

## Audio codec & framing

- Codec: **Opus**, reported as `opusFS320` → 16 kHz, mono, **20 ms frames (50 fps)**.
- Capture is **lossless**: raw Opus packets are stored exactly as received; no
  decode at capture time. (Decode→WAV is an M1 playback-test concern.)
- On the wire: RX notifications are protobuf-wrapped and **fragmented**
  (`index`/`seq`/`num_frags`); fragments are reassembled per index, then Opus
  frames are extracted. Valid Opus TOC bytes observed: `0xb8 0x78 0xf8 0xb0 0x70 0xf0`.

## Live vs backlog (the stitching crux)

- Mode is toggled by `_encodeDownloadFlashPages(batchMode, realTime)`:
  - **live**: `enableRealTimeMode()` → `realTime=1`
  - **backlog**: `enableBatchMode()` → `batchMode=1` (download stored flash pages)
- Each **flash page** carries a millisecond **timestamp** (protobuf field `0x08`)
  — this is the key we stitch by — plus session/recording start/stop markers
  (`did_start_session`/`did_stop_session` in `0x62`; `did_start_recording`/
  `did_stop_recording` in `0x12` sub-fields).
- Our app assigns each backlog frame `timestamp = pageTimestamp + i × 20 ms` and
  merges live + backlog into one timeline by timestamp
  (`app/lib/recording/frame_stitcher.dart`). Reconnect never starts a new
  conversation.

## Open questions / device-discovery TODOs

1. ⚠️ **Batch-download ACK.** Omi tracks `_highestReceivedIndex` /
   `_lastAcknowledgedIndex` and has `acknowledgeProcessedData(index)`
   (`_encodeAcknowledgeProcessedData`, field 7). When/whether the pendant
   requires ACKs to advance the backlog download is unconfirmed. Wire this in M1
   once observed on-device.
2. ⚠️ **Per-frame live timestamps.** We currently stamp live frames with arrival
   time. Confirm this aligns with backlog page timestamps so overlap dedupe works.
3. ⚠️ **Bonding flow.** Confirm the pendant pairs cleanly via `createBond()` and
   that RX notify only works post-bond.
4. ⚠️ **Keepalive.** `onNetworkSocketReconnected()` re-sends enable-data-stream;
   check whether a periodic keepalive is needed to avoid the stream stopping.
5. ⚠️ **MTU.** Omi does MTU natively; verify 512 is granted and improves throughput.
