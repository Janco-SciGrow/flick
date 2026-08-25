# Flick walkthrough: new app to live patch

Every command and output below was run for real against a stock `flutter create`
app. Nothing here is illustrative.

**Before you start:** read the store-policy section in the [README](README.md).
On Google Play this is a real risk; for internal, enterprise or sideloaded
distribution it is not.

---

## The short version

```bash
flick release          # sets everything up, builds, records the baseline
# ...edit some Dart...
flick patch            # builds, diffs, publishes — live immediately
```

`release` writes `flick.yaml`, generates your signing key, adds the plugin to
`pubspec.yaml`, wires the Android manifest and `main.dart`, and registers the app
with your server. It is idempotent, so every run after the first prints nothing
extra. `patch` reads `flick.yaml`, so it needs no flags at all.

---

## Shell syntax

Commands below are written for bash. Only three of them differ on Windows
PowerShell, and each has a PowerShell block beside it. The differences:

| Task | bash (macOS / Linux / Git Bash) | PowerShell (Windows) |
| --- | --- | --- |
| Set a variable | `export FOO=bar` | `$env:FOO = 'bar'` |
| Set one for a single command | `FOO=bar mycmd` | no equivalent — set it on its own line first |
| Chain two commands | `a && b` | `a; b` — `&&` is a parse error in Windows PowerShell 5.1 |
| Run an exe whose path has spaces | `"/c/Program Files/x.exe"` | `& "C:\Program Files\x.exe"` |

`$env:` variables live only in the window that set them, so a second terminal
needs its own copy.

## 1. Start the server

The server needs one secret: an admin token.

```bash
cd flick/packages/flick_cli && dart run bin/flick.dart token
```

```powershell
cd flick\packages\flick_cli
dart run bin/flick.dart token
```

```
7Xn2QpL9vK4mR8tB1yC6hF3dG0sZaEeV5uT2iO4pJ8w   # example only — yours will differ
```

```bash
cd flick/packages/flick_server && FLICK_ADMIN_TOKENS=7Xn2QpL9vK4mR8tB1yC6hF3dG0sZaEeV5uT2iO4pJ8w FLICK_DATA_DIR=../../example/server-data FLICK_PUBLIC_BASE_URL=http://10.0.2.2:8080 dart run bin/flick_server.dart
```

```powershell
cd flick\packages\flick_server
$env:FLICK_ADMIN_TOKENS = '7Xn2QpL9vK4mR8tB1yC6hF3dG0sZaEeV5uT2iO4pJ8w'
$env:FLICK_DATA_DIR = '../../example/server-data'
$env:FLICK_PUBLIC_BASE_URL = 'http://10.0.2.2:8080'
dart run bin/flick_server.dart
```

```
flick-server listening on http://0.0.0.0:8080
  data dir        .../flick/example/server-data
  public base url http://10.0.2.2:8080
  admin tokens    1 configured
  auto-halt       >20% boot failures over 25 boots
```

`FLICK_PUBLIC_BASE_URL` is the origin **devices** download from, so it must be
reachable from the phone. `10.0.2.2` is how the Android emulator reaches your
host; on hardware use your LAN IP; in production, your real HTTPS origin.

Leave it running.

## 2. Install the CLI once

```bash
dart pub global activate --source path flick/packages/flick_cli
```

```
Installed executable flick.
```

If `~/.pub-cache/bin` (Windows: `%LOCALAPPDATA%\Pub\Cache\bin`) is on your PATH
you can type `flick`. Otherwise use `dart pub global run flick_cli:flick` — the
examples below use the short form.

## 3. Point the CLI at your server

```bash
export FLICK_SERVER_URL=http://localhost:8080
export FLICK_ADMIN_TOKEN=7Xn2QpL9vK4mR8tB1yC6hF3dG0sZaEeV5uT2iO4pJ8w
```

```powershell
$env:FLICK_SERVER_URL = 'http://localhost:8080'
$env:FLICK_ADMIN_TOKEN = '7Xn2QpL9vK4mR8tB1yC6hF3dG0sZaEeV5uT2iO4pJ8w'
```

Only needed the first time; after that `flick.yaml` remembers the URL. The token
stays in the environment because it is a secret.

---

## 4. Release

Any Flutter app with an Android platform. This one is a stock
`flutter create --org com.acme easyapp`, untouched:

```bash
cd easyapp && flick release
```

```
Setting up:
  · wrote flick.yaml (app_id: com.acme.easyapp)
  · app will use http://10.0.2.2:8080
    ! derived from http://localhost:8080 — correct for an emulator; use your LAN IP for a physical device
  · generated a signing key at flick-keys.json
    ! keep it secret and back it up — losing it means no shipped build can ever accept a patch again
  · added flick_code_push to pubspec.yaml
  · added dev.flick meta-data to AndroidManifest.xml
    ! enabled usesCleartextTraffic for the plain-HTTP dev server — remove it before you ship
  · added flick-keys.json to .gitignore
  · ran flutter pub get
  · registered com.acme.easyapp with the server

Flutter 3.47.1 (engine 5d531788691ec3404cac0cee66ead4007b177363)
$ flutter build apk --release --build-name=1.0.0 --build-number=1
√ Built build/app/outputs/flutter-apk/app-release.apk (42.1MB)
Reading ./build/app/outputs/flutter-apk/app-release.apk
  arm64-v8a    3.06 MB  90c2a1d7d0e834440ca4bccf728335fe76378b9051a38808093b984179d9f6f5
  armeabi-v7a  3.39 MB  fc91daf19e7600c77853fce0ccc9cbd083f2b793b82f343984c56ce051717852
  x86_64       3.19 MB  255ada70c32826a57ffebb65103e8247af5df962927b225f8d7b415da40eb904

Release 1.0.0+1 recorded for com.acme.easyapp.
Install this exact build, then ship fixes with `flick patch`:
  ./build/app/outputs/flutter-apk/app-release.apk
```

Three ABIs, three baselines — the AOT snapshot is architecture-specific machine
code, so each gets its own patch.

**Install that exact APK.** It is the build your patches are diffed against:

```bash
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

### What it wired for you

`flick.yaml` — commit this, it holds no secrets:

```yaml
app_id: com.acme.easyapp
server_url: http://10.0.2.2:8080     # what the app uses
admin_url: http://localhost:8080     # what the CLI uses
channel: stable
key_file: flick-keys.json
```

`lib/main.dart` — **untouched**. Nothing is added to your Dart code.

Patch health is confirmed natively: the plugin attaches a listener to the
engine's own render callback, so when Flutter paints its first frame the running
patch is marked good. That is a stronger signal than a Dart post-frame callback,
because it only fires once pixels actually reached the surface — a patch that
throws during startup, fails to build its widget tree, or never gets a surface
never reaches it, and gets rolled back.

`android/app/src/main/AndroidManifest.xml`:

```xml
<meta-data android:name="dev.flick.appId" android:value="com.acme.easyapp" />
<meta-data android:name="dev.flick.serverUrl" android:value="http://10.0.2.2:8080" />
<meta-data android:name="dev.flick.publicKey" android:value="MFkwEwYHKoZIzj0CAQ..." />
<meta-data android:name="dev.flick.channel" android:value="stable" />
```

No custom `Application` class, no Kotlin. A `ContentProvider` in the plugin runs
before `Application.onCreate` and reads that meta-data.

---

## 5. Patch

Change any Dart — a string is enough to see it:

```diff
- 'You have pushed the button this many times:'
+ 'Live patch from Flick! Presses:'
```

Do **not** bump `version:` in pubspec. A patch targets the release already on the
device.

```bash
flick patch --notes "live patch demo"
```

```
$ flutter build apk --release --build-name=1.0.0 --build-number=1
√ Built build/app/outputs/flutter-apk/app-release.apk (42.1MB)
Reading ./build/app/outputs/flutter-apk/app-release.apk
  arm64-v8a    delta 155.0 KB (4.9% of 3.06 MB)
  armeabi-v7a  delta 152.3 KB (4.4% of 3.39 MB)
  x86_64       delta 155.4 KB (4.8% of 3.19 MB)

Patch 1 is LIVE for everyone on stable.
Devices pick it up on their next check and run it after the next full restart.
```

**155 KB instead of a 42 MB reinstall.** Worth understanding why it is 5% and not
0.1%: rebuilding a Dart AOT snapshot shifts internal tables well beyond the line
you edited, so a delta never approaches the size of the source diff. The win is
against the APK, not the snapshot.

### Staged rollout instead

`patch` goes live by default. To hold it back:

```bash
flick patch --rollout 0
```

then widen when you are ready:

```bash
flick promote --patch 1 --rollout 10
```

```bash
flick status
```

```
Release 1.0.0+1
  flutter 3.47.1 (engine 5d531788691ec3404cac0cee66ead4007b177363)
  ABIs: arm64-v8a, armeabi-v7a, x86_64

  #   channel   rollout  state     installs  boots(ok/fail)
  1   stable    100%     serving   1         1/0
```

---

## 6. Receive it

Open the app, wait ~5 seconds for the auto-check, then **fully close it** — a hot
restart is not enough, the process has already mapped its snapshot:

```bash
adb shell am force-stop com.acme.easyapp
```

Reopen. Your change is there. The log tells the whole story:

```bash
adb logcat -s Flick
```

```
LAUNCH 1  installed patch 1; active on next cold start
          first frame rendered under patch 0, but patch 1 is now staged; leaving it on probation
LAUNCH 2  booting from patched snapshot: /data/user/0/com.acme.easyapp/files/flick/patches/1/libapp.so
          patch 1 confirmed good
```

### Or check without a device

```bash
flick simulate --arch x86_64
```

Runs every check the on-device updater runs, in the same order — signature,
baseline, download digest, delta application. The fastest way to tell whether a
problem is the server or the app.

---

## Rolling back

```bash
flick promote --patch 1 --halt
```

Devices stop being offered it and fall back to the previous good patch, not the
store build.

You usually will not need it. Here is an actual rollback, captured by shipping a
patch that throws before the first frame:

```
BOOT 3  installed patch 2 · first frame rendered under patch 1 → left on probation
BOOT 4  booting patch 2 → crashes, no frame
BOOT 5  booting patch 1 ← rolled back
        rejecting patch 2: patch 2 already failed on this device
```

The app came back on **patch 1** and blacklisted patch 2 locally. The server saw
it too, and auto-halts fleet-wide once failures cross the threshold:

```
  #   channel   rollout  state     installs  boots(ok/fail)
  2   stable    100%     HALTED    1         0/1
  1   stable    100%     serving   1         1/0
```

---

## Things that will bite you

**"No new patch" forever.** The device's release must match one on the server.
Bumping `version:` in pubspec creates a *new* release with no patches. Check with
`flick status`.

**"no admin token" from the CLI, or the server refusing to start.** The two names differ by one letter: the server reads `FLICK_ADMIN_TOKENS` (plural — it accepts a comma-separated list), the CLI reads `FLICK_ADMIN_TOKEN` (singular).

**Nothing changes after restarting.** You hot-restarted. Force-stop the app.

**"Non-Dart parts of this build differ from the release".** You changed an asset,
a plugin, the manifest, or native code — a patch carries Dart only. The CLI lists
exactly which files moved. Ship a store release, or `--force` if you are certain.

**Engine mismatch.** You switched Flutter versions between release and patch. A
snapshot from a different engine is rejected by the Dart VM at load time, so the
CLI refuses early. Pin your Flutter version in CI, per release.

**Connection refused on the device.** `server_url` in `flick.yaml` points at
`localhost`, which on a phone is the phone. Use `10.0.2.2` on an emulator or your
LAN IP on hardware — and make sure `FLICK_PUBLIC_BASE_URL` on the server matches,
since that is where artifacts are downloaded from.

---

## Going to production

1. Serve over HTTPS, drop `usesCleartextTraffic`, and point `server_url` at your
   real origin.
2. Deploy with [`deploy/docker-compose.yml`](deploy/docker-compose.yml) or the
   [systemd unit](deploy/flick-server.service). Mount a real volume — the data
   directory holds every baseline, and without it you cannot diff new patches
   against shipped releases.
3. Back up `flick-keys.json` and the data directory.
4. Pin your Flutter version in CI, per release.
5. Put a CDN in front. Artifacts are content-addressed and served `immutable`;
   only `/v1/check` and `/v1/events` need to reach the server.
6. For anything risky, `flick patch --rollout 0` then promote in stages, watching
   `flick status` between each.
