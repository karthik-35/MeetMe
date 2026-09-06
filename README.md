# MeetMe

MeetMe is a macOS app that listens to your online meetings and tells you the moment someone says your name. It captures your system audio, transcribes it on-device with whisper.cpp, and fuzzy-matches the transcript against your name and its common mishearings — so you can stay half-tuned-out of a meeting without worrying you'll miss the moment it's actually about you. When it catches a mention, it notifies you on your Mac *and* pushes an alert straight to your iPhone via [ntfy.sh](https://ntfy.sh), so you don't have to be staring at your laptop screen to catch it.

## How it works

```
System audio  →  ScreenCaptureKit  →  whisper.cpp  →  Name matcher  →  Notifications
 (speakers)        (capture)          (transcribe)      (fuzzy match)   (Mac + iPhone)
```

- **Audio capture — ScreenCaptureKit.** MeetMe reads system audio directly, the same signal being sent to your speakers. No virtual audio driver, no BlackHole, no microphone — it doesn't need to "hear the room," it just taps the audio your Mac is already playing.
- **Transcription — whisper.cpp.** Audio is transcribed on-device in rolling 4-second chunks, entirely offline. Nothing is sent to a server.
- **Name matching — a small custom fuzzy matcher.** The transcript is checked against your name plus a list of variants (Whisper transcribes what it *hears*, and it often mishears names in consistent, learnable ways). Matching uses Levenshtein-distance similarity scoring, so a near-miss spelling still counts.
- **Notifications — local + push.** On a match (respecting a configurable cooldown so one mention doesn't fire five alerts), MeetMe sends both a local macOS notification and a push notification to your phone via ntfy.sh.

## Setup

This is a personal Xcode project — it's built and run locally, not distributed as a signed app.

**Requirements:** macOS, Xcode.

1. Clone the repo and open `MeetMe/MeetMe.xcodeproj` in Xcode.
2. **Download the whisper model manually.** This step is not automated by the build. Download `ggml-base.en.bin` (~148 MB) and place it at:
   ```
   ~/Library/Application Support/MeetMe/Models/ggml-base.en.bin
   ```
   The model is available from the [whisper.cpp model repo](https://huggingface.co/ggerganov/whisper.cpp). If MeetMe can't find it, it'll tell you the exact expected path when it launches.
3. **Install [ntfy](https://ntfy.sh/) on your iPhone** (free, on the App Store) and subscribe to the topic configured in MeetMe's Settings — the default is `karthik-meetingping`, but you should pick your own unique topic name (ntfy topics are public by name, so anything guessable can be subscribed to by anyone).
4. Build and run from Xcode. On first launch, MeetMe will prompt for **Screen Recording** permission — this is macOS's way of gating system-audio capture (there's no separate "system audio" permission). Grant it, then quit and relaunch once, since a freshly granted permission usually doesn't apply to the already-running process.

## Usage

1. Launch MeetMe and click **Start Listening**.
2. Join your meeting as normal (Zoom, Teams, Meet, etc.) — audio plays through your speakers exactly as it always does. MeetMe listens in parallel; it doesn't touch or interrupt your meeting audio.
3. When your name comes up, you'll get a notification on your Mac and a push alert on your phone.

## Configuration

Everything is editable at runtime from **Settings (⌘,)** — no rebuild required:

- **Name & variants** — your name plus every mishearing you've seen Whisper produce for it.
- **Fuzzy match threshold** — how close a transcript snippet needs to be to count as a match.
- **Notification cooldown** — the minimum gap between two alerts, so repeated mentions in one breath don't spam you.
- **ntfy.sh topic** — which topic to push phone notifications to.

## Known limitations

- **Speaker audio only.** MeetMe captures what's playing through your Mac's audio output — it won't pick up people talking in a physical room unless their voice is coming through your speakers. It's built for online meetings, not in-person ones.
- **Manual model deployment.** The whisper model has to be placed by hand (see Setup) — there's no download-on-first-launch flow yet.
- **Unit tests only.** The test suite covers pure logic — fuzzy matching, cooldown timing, config persistence — but there's no automated integration test for the full audio → transcription → notification pipeline. That's been verified manually.
- **Not App Store distributed.** This is a personal/educational project, run locally from Xcode.

## Tech stack

Swift · SwiftUI · ScreenCaptureKit · whisper.cpp · ntfy.sh
