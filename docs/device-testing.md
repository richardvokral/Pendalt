# On-phone test checklist (M0 → M2)

Everything here works on the phone alone: no adb, no Android Studio. Results
come back as three things you can share from the app: the **report text**, the
**.ogg recording** and the **log file**.

## 0. Install

1. GitHub → **Actions** → latest green **Android APK** run → *Artifacts* →
   `pendalt-release-<sha>` (unzip → `.apk`). Details: `app/README.md`.
2. The **Pendant** tab's app bar shows `build <sha>`: check that it matches the
   run you downloaded. The app opens on **Days** (or on **Pendant** while no
   pendant is remembered yet).

> ⚠️ Until the signing secrets are added to the repository (`app/README.md`),
> every CI build has a different key, so Android makes you **uninstall** the old
> app first, and **uninstalling deletes the recordings and logs**. Export and
> share anything you want to keep before installing a new build.

## 1. M0: connect and capture

1. **Pendant** tab → **Scan**. The pendant appears with a teal icon and
   `• Limitless`. Tap **Connect**. The app remembers it ("Pendant" row).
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

### 3a. First offload (once)

The pendant still holds old recordings (the first run found pages from June).
**Auto-offload** downloads them and then frees them on the pendant, so
afterwards they exist only on the phone.

1. Connected and recording. **⋮ → Pendant storage**: note the numbers.
2. Turn on **Auto-offload pendant** and confirm. The **Backlog** row shows the
   progress (`round 1: 120 pages of 900, freed to 1219`).
   - Live streaming pauses during a round. Rounds last up to 3 minutes, with
     5 s of live in between, up to 10 rounds. Whatever is left comes with the
     next connect.
3. When Backlog shows `idle`: **⋮ → Pendant storage** again. The oldest page
   should have moved forward (the pendant freed what the phone saved).
   If not, the log says `did not move the oldest page`: send the log (open
   question 1).
4. **Export & check → Whole session**. The old recordings show with their
   dates. **Share** the .ogg if you want to keep them: the pendant no longer
   has them, and uninstalling the app deletes the phone's copy.

### 3b. Reconnect

1. Connected and recording, auto-offload on, note the time. Walk out of
   Bluetooth range (or put the phone in another room) for **2–3 minutes while
   talking** near the pendant.
2. Come back. Within ~30 s Connection returns to `connected` on its own. About
   5 s later Backlog shows a round running, then `idle` again. No buttons.
3. **Export & check → Last 10 minutes** (or **Last hour**). Read:
   - **Gaps**: ideally 0. A gap at the time you walked away means the backlog
     did not cover it.
   - **Backlog duplicating live audio**: frames the pendant re-sent although we
     had them live (open question 2). Not data loss, but it plays twice.
   - **Unaccounted**: ≈ 0 is good. The lines under it say where a negative
     number comes from. Only "a frame or longer inside a recording session"
     can be lost audio. Pauses between pendant sessions and holes under one
     frame are timing, not loss.
4. **Play** and seek to the time you walked away: speech should continue with no
   repeat, jump or click.

**Without auto-offload**, **Pull backlog** runs one download and returns to
live by itself. Nothing is freed, so every pull starts again at the oldest
page. **Live mode** stops a running download.

**In the log** (⋮ → Recent log), lines starting with `BacklogOffloader` show
each round: pages received, what was freed, and `the pendant stored N new pages
during round 1`. That number tells us whether the pendant keeps recording while
it sends its backlog.

## 4. M1: app restart and midnight

1. Swipe the app away (or reboot), reopen, **Connect** again.
2. "Session" shows the **same** path as before (one recording per day), and a
   later export covers audio from before and after the restart.
3. Optional: leave it recording past midnight. "Session" switches to the new
   date by itself, and the log says `rolled over from <yesterday> to <today>`.

## 5. M2: the remembered pendant

1. After a successful Connect, swipe the app away and open it again. Without
   tapping anything, the Pendant tab should show Link `connecting…`, then
   `connected`, and Frames received climbing.
2. Walk out of range (or switch the pendant off) **before** opening the app:
   Link says `not reachable; trying again at hh:mm:ss`, every 30 s → 2 min.
   Come back: it connects on the next try.
3. **Disconnect** → Link `disconnected by you`, no retries. **Connect** brings
   it back. (The next app start connects again: only Forget stops that.)
4. ⋮ → **Forget pendant** → Pendant `none`, and the next start does not connect.

### 5a. Stuck pages and the button

1. **Stuck pages.** After a backlog download, if the pendant skipped pages the
   phone doesn't have, the Pendant tab shows a red card `Pages 20536–20595
   are stuck…`. **Free these pages…** explains what is lost (audio older than
   the time shown) and asks. After **Free them**: Backlog shows a round, and
   when it is `idle`, ⋮ → **Pendant storage** shows the oldest page past the
   card's range (and far fewer used pages); the card disappears. The next
   reconnect's download should take seconds, not minutes. The log says
   `freeing pages … approved on the Pendant tab`.
2. **Button.** While connected, press the pendant's button briefly once,
   then twice quickly. The **Button** row shows `short press at hh:mm · n
   today` (or another kind). If nothing changes, the pendant does not send
   presses in this mode: the log (admin → Logs) has no `PendantButton` line.
   Don't try the long press (2 s) unless you want to see whether it switches
   the pendant off; it is logged too if it arrives.
3. **Guide:** the **?** icon on the Pendant tab opens the pendant guide (LED,
   button, restart, factory reset).

## 6. M2: sync with the web

Setup (once): web admin → **Devices** → create a token → **Copy** the
connection code. In the app: **Settings → Add connection code** (it is
prefilled if it is on the clipboard) → **Save**. Expect `Connected as "<name>"`.

1. **Settings → Sync now** (or the sync icon / pull down on Days). The status
   goes `Reading recordings` → `Uploading <day> <hour>, piece n of m · 40 %`
   (with a bar) → `Fetching days` → `Up to date` or `Uploaded; the server is
   processing`. Sync now also sends audio that is only seconds old. The first
   sync of a long history takes several passes (4 min each, 15 s apart); the
   status says how many hours are left. While a backlog download runs it says
   it is waiting for it.
2. **Days tab**: every day with audio, by when it was *recorded* (the June
   backlog shows as June days). Uploaded days show the server's status:
   `Transcribing 40 %` → `Summarizing` → `Collecting` (today; the day summary is
   written after midnight) → `Done`. For 10 minutes after a sync the list
   refreshes itself every 30 s while the server works.
3. Talk for a few minutes, wait ~5 minutes (a piece goes up once it is 3
   minutes old; sync runs every 5), then pull down on Days. Today shows the new
   conversation; open the day: conversation time, title, summary and the
   transcript under "Transcript (n pieces)".
4. **Same text as the web:** open the same day in the web admin (**Days**) and
   compare the day summary and each conversation's title and summary. They
   must be identical. (Clock times match while the phone's time zone is the
   server's, Europe/Prague by default.)
5. On today's day: **Summarize now** → after a minute or two (pull down) the
   day summary appears without waiting for midnight.
6. **Late backlog:** with auto-offload on, disconnect for 10 minutes while
   talking, reconnect, let the backlog download finish (uploads wait for it),
   then Sync now. The day should show that stretch transcribed once, not
   twice, and the log lists only a few `uploaded … replaced 1` lines.
7. **Offline:** flight mode → Sync now → `Sync failed; retrying later` with the
   error under it. Back online → the next sync catches up.

If something is off: the phone's info, warning and error lines reach the web
admin → **Logs** with the next sync (or 30 s after an error), next to the
server's own errors, so they can be read there without sharing anything.
Otherwise ⋮ → **Share log** from the Pendant tab (lines starting
`SyncService:` and `PendantLink:`), plus a screenshot of the Days screen and of
the same day in the web admin.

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
| `settings.json` | Auto-offload switch, remembered pendant, server address + device token |
| `marks/<yyyy-MM-dd>.jsonl` | The pendant's button presses that day (time, kind), one per line |
| `sync/log-outbox.json` | Log lines waiting to go to the server (web admin → Logs) |
| `sync/catalog.json` | Which days and hours have audio (rebuilt from the index files if deleted) |
| `sync/state.json` | What has been uploaded (deleting it only means re-sending; the server skips what it has) |
| `cloud/` | The server's days and summaries, cached for offline viewing |
