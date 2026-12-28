# Budgie

A tiny macOS menu-bar app for push-to-talk dictation.

**Hold the push-to-talk key** (Right ⌘ by default) to record, **release** to
transcribe. The text is typed into whatever app has focus — or copied to the
clipboard, your choice in Settings. Runs fully offline on parakeet.cpp's C
library by default: Live mode types words as you speak via the cache-aware
Parakeet EOU model bundled in the app. Optional Punctuated mode waits until you
release the key, then transcribes the finished recording with Moondream's
[parakeet-redux](https://huggingface.co/moondream/parakeet-redux) (a ternary
Parakeet TDT 0.6b v3, 213 MB), downloading it on first use.

**Record a meeting** from the menu bar and Budgie captures your microphone as
"Me" and everything the Mac plays as "Them" (a Core Audio process tap, so any
call app works and no bot joins; macOS 14.2+). Both are transcribed on-device
with parakeet-redux a minute at a time while you talk, so when you stop, Budgie
only finishes the last minute and writes one merged, timestamped
`transcript.md` (plus `transcript.json`) into `~/Meetings/<date-time>/`, ready
to hand to Claude or Codex. Words the mic picks up from your speakers are
removed from "Me". The raw audio (`me.wav` and `them.wav`, ~460 MB an hour) is
deleted once the transcript is saved; turn on **Keep audio recordings after
transcribing** in Settings → Meetings to keep it. A meeting that fails to
transcribe always keeps its audio, and Settings can clear audio left in older
transcribed meetings.

## Building from source

This repo holds **only the Budgie app**. The build embeds two things too large
for git -- the parakeet.cpp C library and the Live-mode EOU GGUF model -- so a
fresh clone needs them set up once. The larger Punctuated-mode model is not
bundled; Budgie downloads and caches it in Application Support if the user turns
Punctuated mode on.

### 1. Clone

```sh
git clone https://github.com/mkh09353/budgie.git
cd budgie
```

The setup steps below are run from inside this `budgie/` folder, producing:

```
budgie/
├── Sources/, build.sh, ...   ← the repo (tracked)
├── ParakeetCpp/              ← step 2  (git-ignored)
├── models/                   ← step 3  (git-ignored)
└── TranscribeCpp/            ← step 4  (git-ignored, optional: Live+)
```

### 2. Build the parakeet.cpp C library

```sh
git clone --recursive https://github.com/mudler/parakeet.cpp.git ParakeetCpp
cd ParakeetCpp
git checkout 9a28a3c   # pinned: needed for the redux-packed Punctuated model
git submodule update --recursive
cmake -B build-shared \
  -DCMAKE_BUILD_TYPE=Release \
  -DPARAKEET_SHARED=ON \
  -DPARAKEET_BUILD_CLI=ON \
  -DPARAKEET_GGML_METAL=OFF \
  -DGGML_NATIVE=OFF \
  -DGGML_CPU_ARM_ARCH=armv8.4-a+dotprod+fp16
cmake --build build-shared -j$(sysctl -n hw.ncpu)
cd ..
```

This produces `ParakeetCpp/build-shared/libparakeet.dylib`, which both modes
load through the flat C API in `include/parakeet_capi.h`. `build.sh` copies all
parakeet.cpp dylibs into `Contents/Frameworks/Parakeet/`.
Sparkle is resolved through Swift Package Manager and embedded as
`Contents/Frameworks/Sparkle.framework`.
Metal is intentionally off for now: the current parakeet.cpp/ggml Metal backend
transcribes correctly, but can assert during process teardown on this machine.
`GGML_NATIVE=OFF` with the M1 baseline architecture keeps the library runnable
on every Apple-silicon Mac: ggml's default `-mcpu=native` on an M4 emits i8mm
and SME instructions that crash M1-M3 Macs. Measured on an M4, the portable
build is no slower for either model. `build.sh` refuses a native build.

### 3. Download the Live model

```sh
mkdir -p models
curl -L -o models/realtime_eou_120m-v1-q8_0.gguf \
  https://huggingface.co/mudler/parakeet-cpp-gguf/resolve/main/realtime_eou_120m-v1-q8_0.gguf
```

This produces `models/realtime_eou_120m-v1-q8_0.gguf`, the q8_0 cache-aware
streaming RNN-T model used by default in **Settings... -> General -> Live
mode**. The C streaming API expects 16 kHz mono float PCM; Budgie resamples the
microphone tap before feeding chunks to parakeet.cpp.

### 4. Build transcribe.cpp for Live+ (optional)

Live+ mode runs NVIDIA's Parakeet Unified English model, which streams text with
punctuation and capitals, on [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp)
with Metal. Skip this step and the app still builds; Live+ just reports that its
library is missing.

```sh
git clone --depth 1 --branch v0.6.0 https://github.com/handy-computer/transcribe.cpp.git TranscribeCpp
tools/build-transcribe.sh
```

This applies `tools/transcribe-shim/ggml-metal-idle-heartbeat.patch` (lets
ggml-metal's residency thread sleep when idle instead of waking every 5 ms),
builds transcribe.cpp's static libraries with the same portable CPU flags as
step 2, and links them with Budgie's flat C wrapper
(`tools/transcribe-shim/budgie_transcribe.c`) into one
`TranscribeCpp/build-static/libbudgie_transcribe.dylib` that exports only the
`btc_*` functions, so its ggml never meets parakeet.cpp's. `build.sh` copies it
into `Contents/Frameworks/Transcribe/`. The 731 MB model is not bundled: Budgie
downloads it into Application Support (checking its SHA-256) the first time
Live+ is picked. For a `swift run` build, a copy at
`models/parakeet-unified-en-0.6b-Q8_0.gguf` is used instead.

### 5. Build the app

```sh
APP_OUTPUT_DIR=/Applications ./build.sh
open /Applications/Budgie.app
```

Produces a `Budgie.app` with the parakeet.cpp C library and the Live EOU model
bundled inside, with library paths rewritten to `@rpath`, so Live mode runs on
any Apple-silicon Mac with nothing else installed. Requires macOS 14+ and the
Swift toolchain (Xcode CLT) to build.

`build.sh` signs the bundle with the `MacBird Development` keychain identity by
default. On a machine without that identity, sign ad-hoc instead:

```sh
SIGN_IDENTITY=- ./build.sh
```

Ad-hoc signing works fine for a personal build; it just re-prompts the macOS
privacy permissions on each rebuild. See *Sharing it* below for distribution.

## Distributing it (notarized DMG)

For a download-and-double-click experience with **no Gatekeeper warning**, build
with a **Developer ID Application** certificate, notarize, and ship a stapled
DMG. `build.sh` auto-enables the hardened runtime + secure timestamp for a
Developer ID identity (`Budgie.entitlements` declares the microphone use the
hardened runtime would otherwise block); `release.sh` does the notarize → staple
→ DMG round-trip, then signs the DMG for Sparkle and generates `appcast.xml`.

### One-time setup

1. **Create the Developer ID Application certificate.** This is a distinct cert
   type from the "Apple Development" cert used for local builds — it is *not*
   created automatically by enrolling. Without Xcode installed, use the portal:

   - In **Keychain Access -> Certificate Assistant -> Request a Certificate From
     a Certificate Authority**, enter your email, choose **Saved to disk**, and
     save the `.certSigningRequest`.
   - At <https://developer.apple.com/account/resources/certificates> click **+**,
     pick **Developer ID Application**, upload the CSR, download the `.cer`, and
     double-click it to install. Confirm it landed:

     ```sh
     security find-identity -v -p codesigning   # shows "Developer ID Application: … (TEAMID)"
     ```

2. **Store notarization credentials** (an app-specific password from
   <https://appleid.apple.com> -> Sign-In and Security -> App-Specific Passwords):

   ```sh
   xcrun notarytool store-credentials budgie-notary \
     --apple-id you@example.com --team-id TEAMID --password APP_SPECIFIC_PW
   ```

3. **Keep the Sparkle signing key safe.** Budgie trusts the public key already
   committed in `Info.plist`; the matching private key is stored in this Mac's
   login Keychain under account `com.maxheadley.Budgie`. Export an encrypted
   backup with Sparkle's `generate_keys -x` command and keep it outside the
   repository. On a different release Mac, import that same key with `-f`;
   never generate a replacement key for an existing install base.

### Each release

```sh
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./build.sh
./release.sh
./publish-release.sh
```

This produces a notarized, stapled `Budgie-<version>.dmg` and a signed
`appcast.xml`. `publish-release.sh` creates the matching GitHub Release and
uploads both files. Installed copies read the feed through the release's stable
`latest/download/appcast.xml` URL and can download and install future releases
automatically.

Bump both `CFBundleShortVersionString` and the monotonically increasing
`CFBundleVersion` in `Info.plist` before every release. Sparkle uses the build
number to decide whether an update is newer. The first release containing
Sparkle must still be installed manually; automatic updating starts with the
release after that.

### Local / ad-hoc builds (no Developer ID)

Building with the default `MacBird Development` identity, or ad-hoc
(`SIGN_IDENTITY=- ./build.sh`), still works for personal use but is **not**
notarized, so other Macs show "can't verify the developer." To open such a build
the first time: right-click the app -> **Open** and confirm, or run
`xattr -dr com.apple.quarantine Budgie.app` before launching.

## First launch — grant three permissions

Budgie walks through permissions in its setup assistant. You can reopen it
from **Settings… -> Permissions -> Open Setup Assistant…**:

1. **Microphone** — allow the native macOS prompt to record your voice.
2. **Accessibility** — click **Grant Access**, then drag Budgie from the floating
   helper into the System Settings list and switch it on.
3. **Input Monitoring** — the same drag-and-enable flow lets Budgie detect the
   push-to-talk key. If macOS asks, choose **Quit & Reopen**.

If Budgie is already in a list, just enable its switch. The helper detects the
permission and dismisses itself; setup updates automatically. The same helper
is available from the Permissions tab's **Open Settings** buttons. Dragging
requires a packaged `Budgie.app`; command-line builds show manual instructions.

The Input Monitoring event tap is created at startup; Budgie retries it when
it next becomes active, so a relaunch usually isn't needed after granting.

## Menu bar UI

The icon is a small live instrument:

| Icon | Meaning |
|------|---------|
| bird                  | idle, ready |
| live level bars (red) | dictating — bar heights track your voice |
| red timer             | recording a meeting |
| animated dots         | transcribing |
| warning triangle      | permission missing |

Clicking the icon opens the **Budgie panel**: a floating, non-activating panel
(it never steals focus or your text selection) with two tabs. **Saved** lists
everything you've saved (see below); **Meetings** has **Record Meeting** (live
Me/Them levels, the latest transcribed line and a Stop button while recording)
and your past meetings: click one to open its transcript. A status pill shows
whether dictation is ready, listening or working, a banner offers **Restart to
Update** when an update is waiting, and the footer shows today's speed against
typing. Pin the panel to keep it open while you work in other apps. The **⋯**
menu has Paste Last Dictation, Show Done Items, Clear Done, Open Meetings
Folder, **Settings…** (General, Hotkey, Meetings, Permissions and About),
updates and Quit.

## Saving selections

The dictation key does three things:

| Gesture | Result |
|---------|--------|
| hold            | dictate into the focused app |
| double-tap      | save the selected text |
| tap, then hold  | save the selection and dictate *why* — release to attach the note |

The first press always starts the microphone, so dictation stays instant; live
text is held back for ~0.2 s until the press is clearly a hold. Pressing any
other key with the dictation key (e.g. right-⌘C) never counts as a tap, and
Esc while holding cancels a note.

A save records the selected text plus whatever accessibility exposes about its
source: app, window title, page URL, file path and the text around it. Apps
that don't expose a selection fall back to a synthetic ⌘C, with the clipboard
restored afterwards. **Open** returns to the source — on web pages via a
text-fragment link that scrolls to the exact passage. With nothing selected,
tap-then-hold saves the spoken note on its own.

In the panel: ↑/↓ to move, ↩ to expand, Space to mark done, ⌘C to copy,
⇧⌘C to copy as a numbered list (and tick those items off), ⌥⌘C to copy with
the notes, ⌫ to delete, ⌘F to search. Saves live in
`~/Library/Application Support/Budgie/budgie.sqlite`; deletes are tombstones
and ids are UUIDv7 so a sync backend can be added later. Turn the gesture off
in Settings → Hotkey to make the key plain push-to-talk.

## Configuration

`Sources/Budgie/Config.swift` resolves the parakeet.cpp library from
`Contents/Frameworks/Parakeet/libparakeet.dylib` and the bundled Live model from
`Contents/Resources/realtime_eou_120m-v1-q8_0.gguf`. Punctuated mode uses
`redux-packed.gguf` from `mudler/parakeet-cpp-gguf`, downloading it into
`~/Library/Application Support/Budgie/Models/` on first use. When run outside a
bundle -- e.g. via `swift run` during development -- it can also use matching
files in the repo's `models/` directory.

## Logging

Budgie logs to `~/Library/Logs/Budgie/budgie.log` (rolled over to
`budgie.old.log` at 2 MB) and to the unified log under the subsystem
`com.maxheadley.budgie`. Errors, warnings and any dictation that took more
than 0.5 s from key press to hearing audio are always logged. A slow start
line breaks the time down: how late the main thread handled the key press,
when the mic was ready, first audio, first live text, whether the engine was
warm, and the input device with each mic step (`inputNode`, `installTap`,
`engine.start`).

**Diagnostic logging** (Settings → About) adds the timings of every dictation,
gesture decisions, engine session start-up and a watchdog that reports any
time the main thread is blocked for more than 250 ms. Turn it on with any of:

```sh
defaults write com.maxheadley.budgie diagnosticLogging -bool true   # persists
BUDGIE_DEBUG_LOG=1 ./Budgie.app/Contents/MacOS/Budgie                 # one run
```

Then follow it with `tail -f ~/Library/Logs/Budgie/budgie.log`, or
`/usr/bin/log stream --level debug --predicate 'subsystem == "com.maxheadley.budgie"'`.
Nothing the user says, types or saves is ever logged.

## Notes

- The selected engine loads its model once and keeps it resident, so each
  dictation is just a transcribe call through the parakeet.cpp C library. The
  model is unloaded after 5 minutes idle to reclaim its memory; re-warming
  `mmap`s the GGUF, so it costs only a fraction of a second.
- Punctuated mode's first use needs a network connection to download the larger
  model. Live mode remains active while the download runs, and after that
  Punctuated mode runs offline from the Application Support cache.
- Recordings shorter than 0.3 s are ignored (accidental key taps).
