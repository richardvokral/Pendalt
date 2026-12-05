# On-phone test checklist (M0 → M1)

Everything here works on the phone alone: no adb, no Android Studio. Results
come back as three things you can share from the app: the **report text**, the
**.ogg recording** and the **log file**.

## 0. Install

1. GitHub → **Actions** → latest green **Android APK** run → *Artifacts* →
   `pendalt-release-<sha>` (unzip → `.apk`). Details: `app/README.md`.
2. The app bar shows `build <sha>`: check that it matches the run you downloaded.

> ⚠️ Until the signing secrets are added to the repository (`app/README.md`),
> every CI build has a different key, so Android makes you **uninstall** the old
> app first, and **uninstalling deletes the recordings and logs**. Export and
> share anything you want to keep before installing a new build.

## 1. M0: connect and capture

1. **Scan**. The pendant appears with a teal icon and `• Limitless`. Tap **Connect**.
   - Allow Bluetooth, notifications and "ignore battery optimization".
   - The first connect may show Android's pairing dialog: accept it.
2. Expect within ~20 s:
   - Connection `connected`, Status `recording`.
   - Battery shows a percentage.
   - **Frames received** climbs, about **50 per second** (20 ms Opus frames)
     if the pendant streams continuously. **Bytes received** climbs with it.
     Note whether it pauses during silence: that tells us whether the pendant
     only streams speech.
3. Talk near the pendant for a minute, then **Export & check → Last 10 minutes**.
   - The report should end in `RESULT: intact`.
   - **Play**: you should hear yourself, at normal speed and pitch.

**If it fails**, from the ⋮ menu: **Recent log** to see why, **Share log** to send it.
Typical signs:

| You see | Likely cause |
|---|---|
| Frames stay at 0, status `recording` | Notifications not flowing (CLAUDE.md stop condition). Send the log: it lists the GATT table. |
| Plays as noise / chipmunk / silence | Codec mismatch. Send the .ogg + log. |
| Report shows "Invalid Opus packets" > 0 | Frame extraction problem. Send the .ogg + log. |

## 2. M1: screen off

1. Connected and recording, lock the phone. Leave it 10+ minutes; talk now and then.
2. Unlock. The persistent "Pendant capture" notification should have stayed,
   and Frames received kept climbing while you were away.
3. **Export & check → Last 10 minutes**. Expect `Gaps > 1.0 s: 0` and
   "Unaccounted" near 0.

## 3. M1: reconnect + backlog (the important one)

1. Connected and recording, note the time. Walk out of Bluetooth range (or put
   the phone in another room) for **2–3 minutes while talking** near the pendant.
2. Come back. Within ~30 s, Connection returns to `connected` on its own (no
   tap needed) and frames climb again.
3. **⋮ → Pendant storage**: note the numbers (used pages = backlog waiting).
4. Tap **Pull backlog**. Frames climb while the pendant offloads. When they
   stop, tap **Live mode**. The pendant pauses live streaming during a
   download, so expect a live gap for that time. The download is oldest-first:
   the first pull may bring back weeks-old recordings (shown with their dates
   in the report) before it reaches today's audio.
5. **Pendant storage** again: has "used pages" dropped? (Tells us whether the
   pendant frees pages without an ACK: open question 1.)
6. **Export & check → Last 10 minutes** (or **Last hour**). Read:
   - **Gaps**: ideally 0. A gap at the time you walked away means the backlog
     did not cover it.
   - **Backlog duplicating live audio**: frames the pendant re-sent although we
     had them live (open question 2). Not data loss, but it plays twice.
   - **Unaccounted**: ≈ 0 is good; clearly negative means dropped frames.
7. **Play** and seek to the time you walked away: speech should continue with no
   repeat, jump or click.

## 4. M1: app restart

1. Swipe the app away (or reboot), reopen, **Connect** again.
2. "Session" shows the **same** path as before (one recording per day), and a
   later export covers audio from before and after the restart.

## What to send back

From the report dialog, **Share** sends the `.ogg` plus the report text. From
⋮, **Share log** sends today's and yesterday's log. Upload them to a Google
Drive folder and share the link, or paste the report text straight into the chat.

## Where things are on the phone

App-private storage (`/data/data/com.pendalt.pendant_lifelog/app_flutter/`):

| Path | What |
|---|---|
| `sessions/<yyyy-MM-dd>/audio.bin` | Raw Opus packets exactly as received (lossless, append-only) |
| `sessions/<yyyy-MM-dd>/index.jsonl` | One line per frame: offset, length, timestamp, source, id |
| `exports/<day>-<window>.ogg` | Playable exports (safe to delete; re-export any time) |
| `logs/capture-<yyyy-MM-dd>.log` | App log, kept 7 days |
