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
  decode at capture time. For playback they are muxed byte-for-byte into a
  standard Ogg Opus file (`session_exporter.dart`); the phone's decoder plays it.
- Each packet's duration comes from its TOC byte (RFC 6716 §3.1,
  `opus_packet.dart`): the TOC bytes Omi lists are CELT/Hybrid configurations of
  20 ms (`0xb8 0x78 0xf8`) and 10 ms (`0xb0 0x70 0xf0`).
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
- Our app assigns each backlog frame `timestamp = pageTimestamp + duration of
  the packets before it in the page` (from each packet's TOC byte; 20 ms if
  unparseable) and merges live + backlog into one timeline by timestamp
  (`app/lib/recording/frame_stitcher.dart`). Reconnect never starts a new
  conversation. A page timestamp below 2020-01-01 (the pendant sends `0` when a
  page has none — same threshold as Omi) is treated as missing: the page is
  placed at its arrival time and a warning is logged.
- **Frame identity (de-duplication)** is assigned in
  `app/lib/recording/frame_factory.dart` and stored in `index.jsonl` (`id`):
  - backlog: `B<session>:<seq>:<index>:<rawPageTimestamp>:<i>` — every identifier
    the pendant sent for the page, plus the frame's position `i` in the page. A
    re-delivered page dedupes; two different pages never collide. (The old key
    `session + i` dropped every page after the first one in a session, because
    `i` restarts at 0 on each page.)
  - live: `L<streamEpochMs>:<n>` — a per-stream counter, because byte-identical
    silence frames can arrive in the same millisecond.

## Observed on the real device (first run, 2026-12-05)

From the first Export & check report (no log yet):

- ✅ **Audio path works.** 1905 frames (840 live, 1065 backlog), **0 invalid
  Opus packets**. Handshake, notifications, fragment reassembly and frame
  extraction all work against the real pendant.
- **Live audio comes in bursts**: one payload holds about **1.3–1.5 s of audio
  (~65–75 frames)** and arrives all at once, ~every 1.5 s. Real-time payloads
  go through the flash-page parser in Omi's code
  (`_handleRealTimePayload` → `_extractOpusFramesFromFlashPage`), which fits.
  Stamping frames with arrival time gave every frame of a burst the same
  timestamp, so `FrameFactory.liveBurst` now runs live audio on a continuous
  clock (see decisions.md).
- **Batch mode pauses the live stream.** During "Pull backlog" no live frames
  arrived (a 31 s hole, matching the download). The pendant presumably keeps
  recording to flash meanwhile, so that audio should come back as backlog on a
  later pull: to confirm.
- **Flash holds old recordings with their original timestamps.** The first
  backlog pages were dated **2026-06-07 23:11–23:22** (local), months before
  the download. So backlog download is oldest-first, and the per-day file
  `sessions/<day>/` is the day the audio was *received*, not recorded.
- **Backlog pages are sparse in time**: 21 s of audio over 10 minutes, in
  clusters separated by 1–5 minute holes. Unknown yet whether the pendant only
  stores speech (VAD) or the download was cut short.
- **Backlog transfer looked slow**: ~21 s of audio in the ~31 s the download
  ran. Needs the log (page indexes, timing) and open question 1 (ACK).

## Reconnect

`FlutterBluePlusTransport` (our code) handles link loss:
1. When the link drops while the app wants to be connected, it logs the disconnect
   reason and reports `disconnected`.
2. It retries with exponential backoff (1 s → 30 s cap, unlimited;
   `ReconnectSupervisor`, 15 s per attempt).
3. Each attempt reconnects, re-requests MTU and connection priority, and
   **re-discovers services**, because characteristic handles don't survive a
   disconnect. The full GATT table is logged.
4. Only after that does it report `connected`. Omi's `LimitlessDeviceConnection`
   then re-subscribes to RX and re-sends enable-data-stream
   (`_handleTransportReconnected`), so audio keeps flowing into the **same**
   session file.

After a reconnect the backlog is pulled automatically when **auto-offload** is
on (next section). If the link dropped in the middle of a download, the app first
switches the pendant back to real-time mode.

## Backlog offload and ACK (implemented 2026-12, ⚠️ not yet seen on the device)

`BacklogOffloader` (`app/lib/recording/backlog_offloader.dart`) runs after each
connect and reconnect (5 s after, so the handshake goes first), when the user
taps **Pull backlog**, and when auto-offload is switched on.

**What Omi's code tells us** (verbatim class, not guessed):
- `getStorageStatus()` sends GetDeviceStatus (field 21) and parses
  `oldest_flash_page`, `newest_flash_page`, `current_storage_session`,
  `free_capture_pages`, `total_capture_pages`. Omi counts the pages waiting as
  `newest − oldest + 1` (`getFlashPageCount`).
- In batch mode every delivered page carries an `index` (storage buffer field 5).
  `extractFramesWithSessionInfo()` returns the highest one as `max_index` with
  the comments "Track the highest index for ACK" and "still return maxIndex so
  ACK can advance" (also for diagnostic pages). `acknowledgeProcessedData(index)`
  sends it (field 7, int32 field 1).
- The download command (`_encodeDownloadFlashPages`) has no start-page field:
  the pendant decides where a download starts. Our first device run started at
  pages from June, so without an ACK every download starts at the oldest page.

**What the app does:**
1. Reads the storage status. Automatic offloads skip if it doesn't answer or
   nothing is waiting; the button downloads anyway.
2. Switches to batch mode and collects the pages (each one is written to the
   day's file as it arrives, as before).
3. Every 2 s, if auto-offload is on, ACKs up to the highest page `h` such that
   - every page from the status's `oldest_flash_page` to `h` arrived (a page lost
     in transit or that failed to parse leaves a hole; the ACK stops before it,
     so the pendant keeps that page and sends it again next round),
   - the recording was fsynced after those pages were queued, and no frame
     write failed since the round started.
   Anything unexpected stops ACKs for the round and is logged: no storage
   status, the first page's index differing from `oldest_flash_page`, a page
   without an index.
4. Ends the round when the page that was newest at the start has arrived, when
   no page has come for 15 s (20 s at the start), or after 3 minutes, then
   switches back to real-time mode (`enableRealTimeMode`).
5. With ACKs on, it runs another round (up to 10) after 5 s of live streaming
   if the oldest page moved forward and the number of waiting pages shrank.
   If an ACK doesn't move the oldest page, it stops and logs it (open
   question 1).

Auto-offload is **off by default** (`settings.json`): freed pages exist only on
the phone afterwards, and uninstalling the app deletes them (see
`decisions.md`). With it off, **Pull backlog** downloads once without ACKing.

## Open questions / device-discovery TODOs

1. ⚠️ **Batch-download ACK.** Implemented as above, from Omi's code. To confirm
   on the device: after an offload, does `oldest_flash_page` move forward (the
   log prints the status before and after each round)? Does the next download
   start at the first un-ACKed page? Do page `index` values number the same way
   as `oldest_flash_page`/`newest_flash_page` (the log warns if not)?
2. ⚠️ **Per-frame live timestamps.** Live frames run on a phone-side continuous
   clock anchored to arrival (bursts end at their arrival time), and live and
   backlog frames have different ids, so if the pendant's
   backlog repeats audio that was already streamed live, that audio is currently
   stored **twice** (nothing is lost). Real-time payloads are parsed with the same
   flash-page parser, so they may carry a page timestamp: check on-device whether
   live audio can use the pendant's clock and a page-based id, which would make
   live/backlog overlap dedupe automatically.
   **Measured by:** "Backlog duplicating live audio" in the Export & check report
   (`ContinuityStats.backlogInsideLive`).
3. ⚠️ **Bonding flow.** Confirm the pendant pairs cleanly via `createBond()` and
   that RX notify only works post-bond.
4. ⚠️ **Keepalive.** `onNetworkSocketReconnected()` re-sends enable-data-stream;
   check whether a periodic keepalive is needed to avoid the stream stopping.
5. ⚠️ **MTU.** Omi does MTU natively; verify 512 is granted and improves throughput.
   (The negotiated value is logged on every connect.)
6. ⚠️ **Unparsed notifications in real-time mode.** Notifications that fail
   `_parseBlePacket` are appended to `LimitlessDeviceConnection._rawDataBuffer`.
   Omi's consumer drains that buffer via `extractFramesWithSessionInfo()`,
   heuristically extracting Opus frames from it. We don't call that in real-time
   mode: it's unclear whether those bytes are audio or status packets, and
   draining would consume them. On-device: check whether this happens at all. If
   it does, the buffer grows and those bytes are not recorded, so decide
   how to handle them.
7. ⚠️ **Does the pendant keep recording during a download, and while
   streaming live?** The live stream pauses during a download. The offloader
   logs `the pendant stored N new pages during round n`; N > 0 means the
   download's live hole comes back as backlog in the next round. The storage
   status is also logged every 15 minutes while connected: if
   `newest_flash_page` climbs while live audio streams, the pendant stores
   everything, its flash fills between offloads, and offloading would repeat
   audio we already have live (open question 2).
