# Flick — self-hosted code push for Flutter

Ship Dart-only fixes to Android users without a store release, from infrastructure
you run. Server, CLI and updater are all here; nothing phones home to anyone.

**New here? Start with [GUIDE.md](GUIDE.md)** — a step-by-step walkthrough from
`flutter create` to a shipped patch, with every command and output captured from
a real run.

```
flutter build apk ──▶ flick patch ──▶ your server ──▶ device downloads a
                     (diffs libapp.so)               few KB, verifies the
                                                     signature, swaps the
                                                     snapshot on next launch
```

---

## Read this before you deploy

**Google Play policy is the real constraint, not the technology.** Play's
[Device and Network Abuse policy](https://support.google.com/googleplay/android-developer/answer/16559646)
says an app "may not download executable code (such as dex, JAR, `.so` files)
from a source other than Google Play", with an exception for code that runs in a
virtual machine or interpreter.

A Flutter release build compiles your Dart to **native ARM machine code** inside
`libapp.so`. Flick downloads a patched `libapp.so`. That is downloading an
executable `.so`, and it does not obviously fall under the interpreter exception.
This is the same clause that got `react-native-code-push` apps rejected before it
moved to JS-only bundles.

So, honestly:

| Distribution channel | Verdict |
| --- | --- |
| Internal / enterprise / MDM | Fine. This is the strongest use case. |
| Sideloaded, direct APK, kiosk devices | Fine. |
| Alternative stores (F-Droid excepted, Amazon, Huawei, Samsung) | Check each store's terms. |
| **Google Play** | **Real policy risk.** Many apps ship code push on Play without incident, and enforcement is inconsistent — but the policy text is not on your side, and the downside is app removal. Make this call deliberately. |

Shorebird runs into the same wall on iOS, which is why they
[built a custom Dart interpreter](https://docs.shorebird.dev/code-push/system-architecture/) —
Apple's rule has the same interpreter carve-out. Reproducing that means forking
the Dart compiler, linker and runtime. **Flick does not attempt iOS.** Your iOS
builds keep shipping through the App Store as normal; `FlickCodePush` is inert
there and every API returns a safe default.

---

## What a patch can and cannot change

A patch replaces exactly one file: the Dart AOT snapshot.

**Can change:** any Dart code — logic, widgets, strings, layouts, business rules,
bug fixes, most Flutter-only feature work.

**Cannot change:** assets (images, fonts, JSON in `assets/`), native libraries,
plugins with platform code, `AndroidManifest.xml`, permissions, Java/Kotlin,
Gradle config, the app icon, the Flutter engine version.

`flick patch` compares every non-Dart file in the rebuilt APK against the release
and **refuses to publish** if any of them moved, listing exactly which ones. This
is the mistake everyone makes once: tweak an image, ship a patch, wonder why
nothing changed. Override with `--force` only when you are sure.

---

## How it works on Android

Flutter's engine accepts `--aot-shared-library-name=<path>` and tries the paths
it is given in order, falling back to the snapshot bundled in the APK. Recent
engines validate that path first: it must resolve **inside the app's internal
storage** and end in `.so`, and only then is it given precedence. A path that
fails validation is ignored and the store build runs. Flick is built on that
sanctioned mechanism, not on reflection or a forked engine.

The sequencing matters, and it is why integration needs no code from you:

1. A `ContentProvider` in the plugin runs before `Application.onCreate` — the
   earliest hook in the process — and reads config from manifest `meta-data`.
2. It installs a `FlutterLoader` subclass via `FlutterInjector`.
3. When the engine initialises, that loader injects the argument pointing at the
   verified patch, if one is staged.
4. The engine loads your patched Dart code instead of the bundled snapshot.

A running process cannot swap its snapshot safely — it is already mapped — so a
downloaded patch always takes effect on the **next cold start**.

### Why the download is small

Patches are rsync-style binary deltas against the release baseline, not full
snapshots. In the repo's conformance test, a 700 KB base with an edit, an
insertion and a deletion produced an **8 KB delta — 1.15% of the target**.

Deltas are always against the *release baseline*, never the previous patch, so a
device on patch 1 jumps straight to patch 7 in one download, and a device that
skipped five patches is not stuck fetching a chain.

---

## Safety model

The server is treated as untrusted. It can serve bytes; it cannot decide what
runs.

- **Signed manifests.** `flick keygen` produces an ECDSA P-256 key. The **private
  key never touches the server** — the CLI signs at upload time, and the app
  verifies with a public key baked into the APK. A fully compromised server
  cannot push code, only deny service. (The download URL is deliberately left
  *outside* the signature so it can point at a CDN; the artifact's SHA-256 is
  inside it, which is what actually matters.)
- **Digest chain.** The downloaded bytes are checked against a signed hash, the
  baseline it applies to is checked against a signed hash, and the reconstructed
  snapshot is checked against a signed hash before it is installed.
- **Baseline pinning.** A patch only installs if the device's bundled
  `libapp.so` is byte-identical to the one the patch was diffed against. That
  also guarantees the Dart VM loading it is the one it was compiled for.
- **Crash rollback.** A new patch is on probation until Flutter paints a frame.
  The plugin hooks the engine's own render callback, so this needs no app code
  and cannot be reached by a patch that throws during startup or never gets a
  surface. Two launches without a frame and the updater deletes the patch, rolls
  back to the last good snapshot, and remembers never to install it again.
  Probation is only consumed by launches that attach to an Activity, so an app
  woken headlessly — a broadcast, a background service — cannot burn attempts it
  had no way to confirm.
- **Auto-halt.** Devices report boot outcomes. Once a patch crosses the failure
  threshold (default: >20% of 25 boots), the server stops serving it fleet-wide
  without anyone being awake.
- **Staged rollout.** `flick patch` publishes at 100% so the common case is one
  command, but `--rollout 0` stages silently and `flick promote` widens in steps.
  Bucketing is stable per device, so a cohort only ever grows.
- **Store upgrades wipe patches.** Installing a new build from the store changes
  the install fingerprint and every patch is discarded.

---

## Layout

| Package | What it is |
| --- | --- |
| `packages/flick_protocol` | Wire format, delta codec, signing. Shared by CLI and server. |
| `packages/flick_server` | The self-hosted patch server (shelf). |
| `packages/flick_cli` | `flick` — keygen, release, patch, promote, status, simulate. |
| `packages/flick_code_push` | Flutter plugin + Kotlin updater. |
| `deploy/` | Dockerfile, compose file, systemd unit. |
| `tool/crosscheck.sh` | Dart↔Kotlin conformance check. |

---

## Quick start

```bash
# once: start your server
FLICK_ADMIN_TOKENS=$(dart run bin/flick.dart token) dart run bin/flick_server.dart

# once: install the CLI
dart pub global activate --source path flick/packages/flick_cli
```

Then, in any Flutter app:

```bash
export FLICK_SERVER_URL=http://localhost:8080
export FLICK_ADMIN_TOKEN=<your token>

flick release          # sets everything up, builds, records the baseline
# ...edit some Dart...
flick patch            # builds, diffs, publishes -- live immediately
```

`flick release` is idempotent and does the whole setup on first run: writes
`flick.yaml`, generates the signing key, adds the plugin to `pubspec.yaml`, wires
the Android manifest, and registers the app with your server. Your Dart source is
never modified — patch health is confirmed natively from the engine's first-frame
callback. After that `flick patch` needs no flags.

Patches go live by default. For a staged rollout use `flick patch --rollout 0`,
then `flick promote --patch N --rollout 10`.

To check the pipeline without an emulator, `flick simulate` runs every check the
on-device updater runs, in the same order:

```
signature      VALID
patch          1
type           delta
size           155.0 KB
baseline       matches
download       155.0 KB verified
apply          3.06 MB reconstructed, digest matches
```

Full walkthrough with real output: **[GUIDE.md](GUIDE.md)**.

## Operational notes

**Pin your Flutter version per release.** A snapshot built by a different engine
is rejected by the Dart VM at load time. `flick patch` compares engine revisions
and refuses early, but that only helps if CI uses the same Flutter version that
cut the release. Pin it in CI.

**One release per store build.** `releaseVersion` is `versionName+versionCode`.
Bump the version code for every store upload, or patches will target the wrong
baseline.

**Back up two things:** `flick-keys.json`, and the server's data directory
(`/data` in Docker). The data directory holds every baseline; without it you
cannot diff new patches against already-shipped releases.

**Reclaim disk** once old releases are dead:

```bash
dart run flick_cli:flick gc
```

**Put a CDN in front** if you have real traffic. Artifacts are content-addressed
and served `immutable`, so they cache perfectly. Only `/v1/check` and
`/v1/events` need to reach the server.

---

## Testing

```bash
cd packages/flick_protocol && dart test    # delta codec, signing, rollout
cd packages/flick_server   && dart test    # full server integration
./tool/crosscheck.sh                       # Dart <-> Kotlin conformance
./tool/compile-plugin.sh                   # type-check the Android updater
```

The server suite drives the real HTTP API through a full device lifecycle:
release, patch, signature verification, artifact download, delta application,
rollout gating, auto-halt, fallback-to-previous-patch, channel isolation, and
admin auth.

`crosscheck.sh` is the one that matters most. Dart encodes deltas and Kotlin
decodes them; Dart signs manifests and the Android JCA verifies them. Neither
side's unit tests can cover those seams, and getting one wrong ships a patch that
bricks apps. It compiles the real `DeltaApplier.kt` and runs it against real
Dart-produced fixtures. Run it after touching the delta format or the signing
code — and remember the format is a **compatibility contract** with every app
already in the field.

`compile-plugin.sh` type-checks the updater against the real Flutter embedding
jar. Its job is to catch one specific failure: `FlickFlutterLoader` *overrides* an
engine method, and if a Flutter upgrade ever changes that signature, the override
silently becomes an unused method — code push would stop working with no error
anywhere, and every device would quietly keep running the store build. Run it
when you bump Flutter.

---

## Known limitations

- Android only, by design (see above).
- Dart code only — no assets, no native code.
- Patches apply on the next cold start, never to the running process.
- Debug and profile builds are unpatched: they run Dart from a kernel blob, not
  an AOT snapshot. Everything degrades to a no-op there.
- The metadata store is an in-memory JSON file (atomically rewritten). Correct
  and fast for the tens-of-records a control plane holds; swap in Postgres behind
  `MetadataStore` if you ever manage thousands of apps.
- Delta creation loads both snapshots into memory on the build machine. Fine for
  any real `libapp.so`.
