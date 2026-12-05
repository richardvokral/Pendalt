# pendant_lifelog

Continuous on-device BLE audio capture for the Limitless Pendant, synced with
the web backend in `../web` (see `../CLAUDE.md` for scope and `../docs/` for the
protocol and design decisions). Three tabs:

- **Days**: every day with audio (by recording time) with the server's title,
  status, day summary and conversations (summary + transcript). Same text as
  the web admin's Days page.
- **Pendant**: the M0/M1 test harness (scan/connect, counters, backlog, export &
  check). The first pendant that connects is remembered and connected
  automatically on every start.
- **Settings**: the server's connection code (web admin → Devices) and the sync
  status.

## Build without Android Studio (GitHub Actions)

Every push to `main` that touches `app/` builds two APKs in the cloud
(`.github/workflows/android.yml`): it runs `flutter analyze` and `flutter test`
first, and only produces APKs if both pass.

| APK | Use it for |
|---|---|
| `pendalt-<sha>-debug.apk` | M0 / protocol debugging. Lets `adb run-as` read the app's files. |
| `pendalt-<sha>-release.apk` | Long screen-off / battery runs (M1). Faster and smaller. |

Both are signed with the same stable key, so you can install either one over the other.

**Download on the phone:** github.com → the repo → **Actions** → the latest
green "Android APK" run → **Artifacts** → `pendalt-debug-…`. You need to be
logged in to GitHub. The artifact is a `.zip`: open it in the Files app,
extract it, then tap the `.apk`. Allow "install unknown apps" for your
browser/Files app when asked. To rebuild without pushing, use **Run workflow**
on the Actions tab.

### One-time: stable signing key (repository secrets)

Without these secrets each build gets a throwaway key, and Android then refuses
to install it over the previous build. Uninstalling first would **delete the
recordings stored in the app**. Add 4 secrets under GitHub → Settings →
Secrets and variables → Actions → *New repository secret*:

| Secret | Value |
|---|---|
| `ANDROID_KEYSTORE_BASE64` | the PKCS#12 keystore, base64-encoded on one line |
| `ANDROID_KEYSTORE_PASSWORD` | keystore password |
| `ANDROID_KEY_ALIAS` | key alias (`pendalt`) |
| `ANDROID_KEY_PASSWORD` | key password (same as keystore password for PKCS#12) |

To make a new key yourself (needs a JDK for `keytool`):

```bash
keytool -genkeypair -storetype PKCS12 -keystore pendalt-signing.p12 -alias pendalt \
  -keyalg RSA -keysize 4096 -validity 10000 -dname "CN=Pendalt Lifelog"
base64 -w0 pendalt-signing.p12   # -> ANDROID_KEYSTORE_BASE64
```

Keep a backup of the keystore and password. Never commit it.

## Recordings and logs from the phone (no adb)

The Pendant tab has it all; step-by-step tests in `docs/device-testing.md`:

- **Export & check** writes a playable `.ogg` of the last 10 min / hour / day,
  shows the continuity report, and can **Play** or **Share** it (e.g. to Google
  Drive).
- **⋮ → Recent log / Share log** shows or shares the app's log file.
- **⋮ → Pendant storage** shows how many flash pages the pendant holds.

## Logs over USB (optional, platform-tools only)

Install only Android **platform-tools** (a small zip containing `adb`), enable
USB debugging (or *Wireless debugging* on Android 11+), then:

```bash
adb install -r pendalt-<sha>-debug.apk
adb logcat -s flutter        # the app's BLE/recording log (works in release too)
adb logcat | grep -iE "ble|gatt|bluetooth"   # native GATT errors
# Pull a recorded session (debug APK only):
adb exec-out run-as com.pendalt.pendant_lifelog tar c app_flutter/sessions app_flutter/logs > pendalt.tar
```

## Local build (optional; still no Android Studio)

Flutter SDK 3.44.2 + JDK 17 + Android command-line tools (`sdkmanager`), then
`flutter doctor --android-licenses` and, from `app/`:

```bash
flutter pub get
flutter test
flutter run            # phone over USB/wireless: live logs + hot reload
flutter build apk --debug
```

Set `PENDALT_KEYSTORE`, `PENDALT_KEYSTORE_PASSWORD`, `PENDALT_KEY_ALIAS` and
`PENDALT_KEY_PASSWORD` to sign local builds with the same stable key as CI.
