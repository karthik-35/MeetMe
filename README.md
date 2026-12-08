# MeetMe

A native macOS prototype that detects possible mentions of your name in system audio and alerts you. MeetMe combines ScreenCaptureKit, audio resampling, local Whisper inference, and configurable fuzzy matching in a SwiftUI app.

The engineering focus is Swift + C/C++ interoperability, stateful audio conversion, and concurrency: inference runs outside the UI actor, overload drops chunks instead of accumulating work, and stopped sessions cannot consume stale transcription results. Alerts use configurable name variants, string-similarity thresholds, and cooldowns. This is an educational prototype, with no accuracy or real-time guarantee.

## Architecture

```text
ScreenCaptureKit (eligible system/meeting audio)
    ↓
Audio capture + AVAudioConverter (requested 48 kHz stereo → 16 kHz mono Float32)
    ↓
Independent 4-second chunks + backpressure (one inference in flight; drop when busy)
    ↓
Transcriber actor → whisper.cpp C API → ggml CPU / Apple Accelerate (local inference)
    ↓
Stale-result filtering (discard after Stop, stream failure, or model change)
    ↓
NameMatcher (normalized 1–3 word windows + Levenshtein similarity)
    ↓
Cooldown → local macOS notification / optional explicitly configured ntfy.sh delivery
```

| Component | Responsibility |
| --- | --- |
| [AudioCapture.swift](MeetMe/MeetMe/AudioCapture.swift) | Configures an `SCStream` against the first available display, registers only an audio output, excludes MeetMe's own audio, and converts the actual input format to Whisper's format. No microphone input or video frame output is registered. |
| [Transcriber.swift](MeetMe/MeetMe/Transcriber.swift) | Owns one Whisper context in an actor. Loads model weights in a detached task and calls the synchronous `whisper_full` C API outside the main actor. Uses English transcription, CPU inference, and at most eight worker threads. |
| [NameMatcher.swift](MeetMe/MeetMe/NameMatcher.swift) | Removes punctuation and spacing for comparison, searches windows of up to three words, and compares configured spellings using edit distance. Returns the strongest match and surrounding words. The score is string similarity, not a calibrated recognition probability. |
| [MeetingCoordinator.swift](MeetMe/MeetMe/MeetingCoordinator.swift) | Keeps observable UI state on the main actor, persists settings, and connects capture, inference, matching, and alerts. |
| [TranscriptionGate.swift](MeetMe/MeetMe/TranscriptionGate.swift) | Allows one inference at a time. Chunks arriving while inference is busy are dropped and logged. Stop, stream failure, and model changes invalidate stale results. An already executing C call finishes before another inference is admitted. |
| [Notifier.swift](MeetMe/MeetMe/Notifier.swift) | Reserves a cooldown before awaiting delivery, submits local notifications, and optionally sends a snippet to ntfy.sh. Phone delivery errors are logged separately; the UI notification outcome describes the local channel. |

Audio callbacks and converter state use a serial dispatch queue. Stream lifecycle and UI changes use the main actor. The Whisper actor serializes access to its C context; synchronous inference has no suspension point that could allow concurrent access. Actor isolation keeps inference off the UI actor, but does not promise a dedicated thread or real-time scheduling.

MeetMe's original application code is Swift. The C++ inference engine and ggml kernels are upstream dependencies integrated through a C bridging header and static linking; they were not implemented by this project. Metal, Core ML, CUDA, and cloud speech APIs are not used in this build.

## Privacy

- Audio is processed in memory. The application does not write audio recordings or transcript files. Activity holds at most 200 entries and hides transcript/name text by default. **Show transcript text in Activity** is an explicit, session-only diagnostic option; turning it off removes transcript and match entries. Transcript snippets, topics, and response bodies are not written to application console/OS logs.
- Recognition and name matching run locally once a model is installed. Dependency and model downloads require a network connection during setup.
- Phone alerts are **disabled by default**. Sending requires both **Enable phone alerts via ntfy.sh** and a valid topic entered in Settings. Upgrading older saved settings clears their topic and leaves phone delivery disabled while preserving recognition settings. Enabling delivery sends the matching transcript snippet to that external service. Public topics are readable by anyone who knows the topic name; a unique name is not authentication. See [ntfy's topic guidance](https://docs.ntfy.sh/publish/#topic).
- macOS notifications also contain a transcript snippet and may be visible on the lock screen or retained by Notification Center. Settings are stored in the app's `UserDefaults` container.
- Use only with audio you have permission to process. Capture covers eligible system audio, rather than a selected meeting app; unrelated audio can also be transcribed.

## Build from a fresh checkout

Requirements:

- macOS 14 or later is the deployment target. Runtime validation on older macOS versions is still needed.
- Full Xcode 26 or later with a Swift 6.2-capable compiler. This project uses default main-actor isolation and `nonisolated` type declarations; Command Line Tools alone are insufficient.
- CMake 3.22 or later on `PATH`, plus the macOS-provided `curl`, `shasum`, and `tar`.
- Apple Silicon is the tested runtime platform. The setup script also supports building `x86_64` libraries; Intel runtime behavior needs validation on Intel hardware.

```sh
git clone https://github.com/karthik-35/MeetMe.git
cd MeetMe
xcodebuild -version
cmake --version
bash scripts/setup_whisper.sh

xcodebuild build \
  -project MeetMe/MeetMe.xcodeproj -scheme MeetMe -configuration Debug \
  -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath .build/xcode CODE_SIGN_IDENTITY=-
```

The script downloads whisper.cpp **v1.8.2**, pinned to revision `4979e04f5dcaccb36057e059bbaed8a2f5288315`, verifies the source archive with SHA-256, and builds its bundled ggml. It generates matching headers under `MeetMe/ThirdParty/whisper/generated/include` and five static archives under `MeetMe/ThirdParty/whisper/lib/<architecture>`:

```text
libwhisper.a  libggml.a  libggml-base.a  libggml-cpu.a  libggml-blas.a
```

Xcode resolves these paths relative to the project and links C++ and Apple's Accelerate framework. Apple SDK frameworks used by Swift are linked through module imports. There are no Swift package or Git submodule dependencies. Third-party outputs, model weights, and build products are ignored; do not add them to Git. Run the setup script before opening/building the project. Xcode does not download or compile these dependencies automatically.

For Xcode's GUI, open `MeetMe/MeetMe.xcodeproj`, select the shared **MeetMe** scheme and **My Mac**, then build/run. The command above uses local ad hoc signing, with no embedded developer team. If your Xcode signing setup requires it, select your own team locally. Permission behavior can change with the app's signature and location. This is a local development workflow, not a notarized distribution.

A Release build may request both architectures. Either explicitly build only your native architecture by adding `ARCHS="$(uname -m)"` to the `xcodebuild` command, or first prepare both sets of archives:

```sh
ARCH=arm64 bash scripts/setup_whisper.sh
ARCH=x86_64 bash scripts/setup_whisper.sh
```

`GGML_NATIVE=OFF` avoids tuning the archives solely for the build machine. The x86_64 build enables SSE4.2, AVX, AVX2, FMA, and F16C through ggml defaults; it requires a compatible CPU and is not a baseline build for every Intel Mac.

## Install a model and run

1. Launch the built app once. It creates its Models directory and reports the expected model path if the model is missing. **Open Models Folder** opens that directory. Because App Sandbox is enabled, the ordinary `~/Library/Application Support/MeetMe` directory is not the default location.
2. With the default bundle identifier, install `ggml-base.en.bin` (about 148 MB / 142 MiB) in the sandbox directory below. If you changed the identifier, use the exact directory shown by the app instead.

```sh
MODEL_DIR="$HOME/Library/Containers/com.karthik.MeetMe/Data/Library/Application Support/MeetMe/Models"
mkdir -p "$MODEL_DIR"
curl --fail --location --retry 3 \
  'https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-base.en.bin' \
  --output "$MODEL_DIR/ggml-base.en.bin.partial"
printf '%s  %s\n' \
  'a03779c86df3323075f5e796cb2ce5029f00ec8869eee3fdfb897afe36c6d002' \
  "$MODEL_DIR/ggml-base.en.bin.partial" | shasum -a 256 --check && \
  mv "$MODEL_DIR/ggml-base.en.bin.partial" "$MODEL_DIR/ggml-base.en.bin"
```

3. Quit and relaunch after installing the model. In **Settings (⌘,)**, enter your name and optional known mishearings. Defaults contain no name or variants. For example, a hyphenated variant can match the equivalent two-word transcription. Tune the similarity threshold and cooldown as needed.
4. Click **Start Listening**, grant the ScreenCaptureKit recording permission macOS requests, and grant Notifications if you want local banners. You may need to quit/relaunch after granting recording permission. Play eligible system audio and inspect the activity view.
5. Optional: subscribe to a new topic in a phone client, enter it in Settings, and explicitly switch on **Enable phone alerts via ntfy.sh**. Topics must contain 1–64 letters, digits, `_`, or `-`. Keep the switch off for local-only alerts. No authenticated-topic configuration is implemented. Previously used personal topics are retired; no historical topic is a default.

The app also offers `tiny.en` and `small.en` models. Download the corresponding `ggml-tiny.en.bin` or `ggml-small.en.bin` from the [upstream model repository](https://huggingface.co/ggerganov/whisper.cpp) into the same directory before selecting it. Model loading can briefly require memory for both old and new contexts.

## Tests and validation

After preparing dependencies:

```sh
xcodebuild test \
  -project MeetMe/MeetMe.xcodeproj -scheme MeetMe -configuration Debug \
  -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath .build/xcode CODE_SIGN_IDENTITY=-
```

The Swift Testing suite covers name matching and normalization, isolated settings persistence, cooldown boundaries, opt-in notification request construction, stale-result rejection/backpressure, peak levels, and synthetic stereo-to-mono resampling. These tests do not capture live meeting audio or send phone notifications. As hosted app tests, they launch the app and may load an already installed model. Startup requests no system permission; recording and notification prompts wait for an explicit **Start Listening** action. Models are not required for these unit tests.

Local validation (December 8, 2026): Xcode 26.6 on macOS 26.6.2, Apple Silicon. A fresh source-only copy, in a path containing spaces and initially without dependency or Xcode outputs, ran the workflow's bootstrap, unsigned Debug build, all **30 tests across 6 suites**, and unsigned native Release build successfully. Actionlint accepted the workflow. This is local workflow-equivalent validation, not a hosted GitHub Actions result.

The earlier audit also linked a universal arm64/x86_64 Release build and ran a separate native C API smoke test using the checksum-verified `base.en` model and whisper.cpp's public JFK sample. That smoke test recognized expected words; it did not exercise the app's live capture-to-notification path.

Live ScreenCaptureKit permissions, meeting-app compatibility, notification delivery, long-run capture, recognition quality, and end-to-end alert latency require manual validation. No automated full meeting-to-alert test, recognition benchmark, or latency guarantee is provided.

## GitHub Actions

[macos.yml](.github/workflows/macos.yml) runs on pushes to `main`, pull requests, and manual dispatch. It selects an arm64 `macos-26` runner and Xcode 26.6, bootstraps the checksum-verified Whisper/ggml revision from source, builds Debug, runs the full test suite, and builds native Release. Every build/test command sets `CODE_SIGNING_ALLOWED=NO` and clears `DEVELOPMENT_TEAM`; no Apple account, signing certificate, repository secret, or model download is required. The project retains App Sandbox and its normal local development signing settings.

The workflow uses read-only repository permissions, a commit-pinned checkout action with credential persistence disabled, a 20-minute timeout, and cancellation of superseded runs. Dependencies are rebuilt without a binary cache to keep the setup verifiable. Workflow syntax and equivalent commands can be validated locally; the first hosted Actions run must still be observed after the changes are eventually pushed. No passing CI badge is claimed here.

## Demo to record (20–40 seconds)

This is a recording plan, not evidence of a completed demo. Use synthetic speech or a consenting recording; no real meeting content is needed.

Before recording, install the model, grant recording/notification permissions, enable macOS banner notifications for MeetMe, and ensure Focus will not suppress them. In Settings, set the name to **Alexandra**, leave the phone-alert switch **off** and topic **blank**, and turn on **Show transcript text in Activity** for this synthetic example only. Keep the default cooldown at 30 seconds. Show the actual selected model and its Ready state.

You can prepare and play a synthetic system-audio example using macOS tools, outside the repository:

```sh
say -o /tmp/meetme-demo.aiff "Alexandra, could you share the project update?"
afplay /tmp/meetme-demo.aiff
```

Play the file from another app/process: MeetMe excludes its own audio and does not capture a person speaking into the room. Label the example **synthetic system audio**; it does not demonstrate compatibility with a particular meeting app.

| Approximate time | What to show |
| --- | --- |
| 0–5 s | Settings with Alexandra, phone alerts off, and the selected model; then the MeetMe window showing Ready. |
| 5–10 s | Press Start Listening. Keep MeetMe visible, bring the audio player or a clean terminal to the foreground, and play the sentence above. Keeping MeetMe inactive allows normal background banner behavior. |
| 10–25 s | Show the actual transcript, possible name match and similarity, numeric chunk processing time, and the local **Your name was mentioned!** notification containing the recognized snippet. Recognition spelling and timing may differ; show what actually happens. |
| 25–35 s | If time permits, replay within the cooldown and show a skipped alert. Press Stop and show Idle. |

Keep playback through the first alert continuous. Use the real duration even if it exceeds 40 seconds; label any edits. Hide unrelated windows, personal terminal prompts/paths, account details, notifications from other apps, and any topic names or subscription URLs. Show only the synthetic transcript. Turn transcript diagnostics off and clear Activity after recording. Do not enable external delivery just for the demo.

### Measuring latency honestly

Activity records **handoff → result** in milliseconds with a monotonic `ContinuousClock`. This measures from accepting a completed chunk until its transcription result returns to the main actor, including scheduling/inference overhead. It excludes chunk collection (nominally four seconds), earlier capture/conversion delays, name matching, and notification/network delivery. Stale results are discarded without logging transcript text or timing for the new session.

For speech-to-banner latency, use the continuous recording's audio/video timeline: mark the end of the spoken name and the first visible banner frame. Report that definition, model, Mac/CPU, macOS, chunk size, and several actual trials, including missed detections and overload drops. Unit-test execution time is not speech latency. No performance numbers or end-to-end measurements are supplied by this recording plan.

## Limitations

- Four-second chunks do not overlap. Words split across a boundary can be missed. Stop discards the unfinished audio chunk and converter tail.
- Slow inference drops incoming chunks to bound memory use. Alert latency includes chunk collection, inference, scheduling, and notification delivery. This is not a real-time guarantee.
- Short names, accents, noise, music, and Whisper hallucinations can cause false alerts or missed mentions. Peak-amplitude and no-speech filters are heuristics, not a full voice activity detector.
- Matching examines at most three transcript words and has no speaker identification or understanding of whether a mention is directed at you.
- The stream is attached to the first available display and is not restricted to a meeting app. There is no microphone capture, per-app picker, or automatic display/device recovery. A stream failure requires restarting capture.
- A running synchronous inference cannot be interrupted. Its result is discarded after Stop or a model change. A notification already submitted to macOS or the network may still arrive.
- Foreground notification banners depend on macOS behavior; no notification-center delegate customizes foreground presentation. Phone delivery is best-effort and has no app-level retry queue.
- The windowed app has no menu-bar agent or launch-at-login service. It has no bundled model, automatic model download, installer, signing/notarization pipeline, or measured production reliability.

## Licensing

No license has yet been selected for MeetMe's original code. Public visibility alone does not grant an open-source license. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for the pinned whisper.cpp/ggml MIT notice, model attribution, and Apple framework terms. Select an application license before presenting this as an open-source release.
