# CallScribe

A menu bar button that records your Mac — both sides of a call, or a meeting in
the room — and transcribes it locally the moment you stop.

Everything runs on your machine. No account, no cloud, no audio leaves the Mac.

```
[00:00:00] Them:
  Could you send the revised quote before Friday?

[00:00:09] Me:
  Yes — I'll have it over to you Thursday morning.
```

## Install

Requires Apple Silicon and macOS 15 or newer.

Download `CallScribe-<version>.dmg` from the
[latest release](https://github.com/chrisperkles/CallScribe/releases/latest),
open it and drag CallScribe into Applications. A microphone icon appears in the
menu bar.

Then, in the app:

1. Click the icon and pick a speech model — downloaded once, reused forever.
   **Cohere Transcribe 2** (2.3 GB) is the recommended one.
2. Start a recording. macOS asks for **Microphone** and **audio recording**
   permission. Both are required.

CallScribe starts with your Mac from then on.

### Updates

Once a day CallScribe checks for a new version. One it finds waits in the panel
as **Update to CallScribe …** — click it, then *Install and Relaunch*. Never in
the middle of a call: an update accepted while recording goes in once the
transcript is done. *Check for Updates…* in the panel's ⚙︎ menu checks now.

### From source

```sh
git clone https://github.com/chrisperkles/CallScribe.git
cd CallScribe
./install.sh
```

The script installs what's missing (Xcode Command Line Tools, `cmake`), compiles
the speech engine, builds the app and launches it. `./build.sh` rebuilds and
reinstalls without the prerequisite checks. Releases are cut with `release.sh` —
see [RELEASING.md](RELEASING.md).

## Using it

Click the menu bar icon and choose:

- **Call** — Zoom, Teams, Meet, FaceTime, a phone call on speaker.
  Captures the far end (what your Mac plays) and you (your microphone) as two
  separate tracks, then merges them into one labelled transcript.
- **Room** — people sitting together. Microphone only,
  transcribed without guessing who said what.

You don't have to remember: when another app opens the microphone — a Zoom or
Teams call, FaceTime, Meet in a browser tab — a small **Record this call?**
popup appears in the top-right corner. **Record** starts a call recording,
**Not now** (or waiting 25 seconds) makes it go away, and it asks once per call.
Nothing is recorded unless you click. Turn it off with *Ask to record when a
call starts* in the panel's ⚙︎ menu.

The same popup comes back when the call app lets go of the microphone while
you are recording: **Call ended — stop recording?** **Stop** transcribes right
away; ignoring it keeps recording, so a false alarm never cuts a call short.

**Stop & Transcribe** when done. A notification appears when the transcript is
ready. Output lands in `~/Recordings/CallScribe/<date and time> – <title>/`:

```
them.m4a         the far end
me.m4a           you
transcript.txt   merged, chronological, labelled
meta.json        title, short summary, names, to-dos (with Apple Intelligence)
```

In `transcript.txt` a new timestamped heading starts when the speaker changes,
after half a minute of silence, and every three minutes of one person talking,
so a long stretch stays easy to find your way around in.

### Screen videos

**Screen** or **Window** under *Video* saves a video of the screen with its
sound: what the Mac plays (the call, a video, an app) and your microphone,
mixed into one track. Click either button, then click the display or window
in the picker macOS shows. **Stop** in the panel — or the screen recording
icon macOS puts in the menu bar — ends it, and the finished `.mp4` appears in
Finder, in `~/Recordings/CallScribe/Screen Recordings/`.

During a call recording the section reads **Add video to this call**: start a
video at any point in the call, from the screen or one window. It goes into
the call's folder, named after where in the call it starts
(`video 00.12.34 – Zoom.mp4` began 12 minutes 34 seconds in, matching the
transcript's timestamps), and stops with **Stop & Transcribe**. Several videos
per call are fine. The transcript still comes from the call's audio tracks.

The small menu next to *Video* (🔊 1080p) sets the sound (Mac sound,
microphone) and the size:

| Size | Picture | About |
|---|---|---|
| Small | 720p | 0.6 GB per hour |
| Standard (default) | 1080p | 1.4 GB per hour |
| Full | the screen's own, up to 4K | up to 10 GB per hour |

macOS records at a bitrate of its own choosing (about 19 Mbit/s for a busy
1080p screen), so Small and Standard videos are re-encoded once the recording
ends — 1080p at about 3 Mbit/s, 720p at about 1.4 Mbit/s — the way call audio
is compressed after the transcript. The panel shows *Making the video
smaller*; the original is only replaced once the smaller copy checks out. The
first video may ask for **Screen & System Audio Recording** permission.

### Titles

On macOS 26 or later with Apple Intelligence turned on, CallScribe reads the
transcript with Apple's on-device model and names the folder after the call —
`2026-11-23 13.22.17 – Reform – Challenge-App` instead of just the date. It runs
on the Mac like everything else; nothing is sent anywhere. Rename a folder in
Finder whenever a title is off: keep the date at the front and CallScribe shows
your name for it.

Everywhere else — macOS 15, a Mac without Apple Intelligence, Apple Intelligence
turned off or still downloading, or a call it declines to summarise — recordings
keep their date names, exactly as before. Turn titles off with *Name recordings
with Apple Intelligence* in the panel's ⚙︎ menu.

For recordings made before titles existed:

```sh
/Applications/CallScribe.app/Contents/MacOS/CallScribe --title-all --dry-run   # show the titles
/Applications/CallScribe.app/Contents/MacOS/CallScribe --title-all             # rename the folders
```

### Disk space

While recording, CallScribe writes uncompressed audio (about 1.2 GB per hour),
because that survives a crash mid-call. Once the transcript exists it is
replaced by AAC `.m4a` — about 40 MB per hour, the same for speech. Recordings
from earlier versions are compressed the same way the first time the new version
starts. A file is only deleted after its compressed copy has been checked.

## Getting good transcripts

- **Wear headphones on calls.** On speakers your microphone also picks up the far
  end. CallScribe strips most of that echo: a line on your side goes when the
  far end was louder at that moment and said the same words. Some of it still
  gets through as lines repeated under *Me*, because on a speakerphone the echo
  can be as loud as your own voice. Headphones remove the problem entirely.
- **In a meeting room, put the Mac near whoever is talking**, or use an external
  mic. A laptop at the end of a long table gives thin audio, and thin audio
  transcribes badly.
- **Set your languages** in the panel's ⚙︎ menu (Languages: German, English, …). With
  several, each side of the call gets whichever of them it sounds like. Left on
  "any", a call can come out in a language nobody spoke. With one language set,
  Whisper writes everything in it; Cohere Transcribe writes down what was
  actually said, so an English sentence in a German call stays English.

### Speech models

| Model | Download | |
| --- | --- | --- |
| Cohere Transcribe 2 | 2.3 GB | Best accuracy. Default. 14 languages, German and English among them |
| Cohere Transcribe 2 nano | 505 MB | Small and quick, about as accurate as Whisper Turbo |
| Whisper Turbo | 574 MB | The previous engine, 99 languages |

Switch under ⚙︎ › Speech Model. A model that isn't on disk yet downloads in the
background while you keep recording, and takes over once it has been checked.
Whoever still runs Whisper sees a one-time offer to move to Cohere in the panel.

On German calls Cohere Transcribe gets far fewer words wrong ("Also, Chris"
where Whisper heard "Also Christ"), writes whole sentences with punctuation
instead of half-line fragments, and drops "ähm", stutters and restarts. It is
also about three times faster: a 60-minute call (two tracks, two hours of
audio) transcribes in about a minute on an M5 Max, using about 3 GB of memory.

Everything still runs on the Mac. Neither model sends audio anywhere.

## Before recording other people

Recording a conversation is regulated differently depending on where the
participants are. In Austria and most of the EU, tell them and get their
agreement. CallScribe does not announce itself.

## Settings

```sh
defaults write at.skyline.CallScribe languages "de,en"     # what the panel sets; "" = any
defaults write at.skyline.CallScribe language de           # older key: always this one, overrides the panel
defaults write at.skyline.CallScribe recordingsRoot ~/Documents/Calls
defaults write at.skyline.CallScribe modelPath /path/to/model.gguf  # or a whisper ggml-*.bin
defaults write at.skyline.CallScribe nameRecordings -bool false   # no titles
defaults write at.skyline.CallScribe compressAudio -bool false    # keep the raw .caf files
defaults write at.skyline.CallScribe corrections "Lansing=Lenzing, Kai-Burg=KRAIBURG"
```

`corrections` fixes names speech recognition keeps mishearing, as whole words
and ignoring case, in every new transcript and in the titles.

Read again at the start of every recording — no restart needed.

## When something's wrong

```sh
/Applications/CallScribe.app/Contents/MacOS/CallScribe --selftest 10
```

Records ten seconds, transcribes it, and prints a diagnostic: engine and model in
use, whether permissions were granted, and the measured level of each track. Add
`--meeting` to test room mode.

```sh
/Applications/CallScribe.app/Contents/MacOS/CallScribe --transcribe ~/Recordings/CallScribe/"2026-11-10 14.01.18"
```

Rebuilds `transcript.txt` from the audio already in a session folder (`.caf` or
`.m4a`), for a recording whose transcription failed or that you repaired by hand.

### Log and error reports

CallScribe keeps a technical log at `~/Library/Logs/CallScribe/CallScribe.log`
(⚙︎ › Show Log File): which devices were in use, what the recorders and the
speech engine did, what failed.

When something goes wrong — a recorder stopping mid-call, a failed
transcription, a video that couldn't be saved, a crash — CallScribe sends an
anonymous report to Skyline, which arrives there as an e-mail. It contains:

- CallScribe's version, the macOS version, the Mac model (e.g. `Mac16,6`), memory
- the step that failed, and the error's code and message
- the default microphone and output: kind (built-in, USB, Bluetooth…), maker,
  sample rate, channels — not their names
- the speech model and the language setting
- the last lines of the log above; for a crash, where in the code it happened

Never audio, transcripts, titles, names of people, file or folder names, or the
names of your Mac or your account: those are removed before anything is
written to the log, and no ID is stored on your Mac. The same problem is sent
at most once a day, ten reports a day at most.

Switch it off under ⚙︎ › Send Anonymous Error Reports
(`defaults write at.skyline.CallScribe sendErrorReports -bool false`). To see
exactly what a report from your Mac would contain:

```sh
/Applications/CallScribe.app/Contents/MacOS/CallScribe --report-test --dry-run
```

Without `--dry-run` it sends that as a test report.

## How it works

macOS 14.4 added Core Audio *process taps*, which let an app read system output
directly. CallScribe creates a private global tap wrapped in a private aggregate
device — so there's no BlackHole or virtual driver to install, no output device to
switch before a call, and you still hear the call normally while it records.
The aggregate runs on the output device's clock. When that device has a
microphone of its own (a USB headset or conference speakerphone), its input
arrives ahead of the tap's; CallScribe reads only the tap.

The microphone is recorded separately rather than mixed in, which is what makes
speaker labelling possible. Both tracks are converted to 16 kHz mono with
AVFoundation, transcribed by Cohere Transcribe (or whisper.cpp, whichever the
model is for), and merged by timestamp.

Cohere Transcribe runs in [CrispASR](https://github.com/CrispStrobe/CrispASR),
a ggml-based engine. It is given:

- **Silero voice activity detection.** It slices the audio at pauses. On fixed
  30-second windows Cohere writes text over long silences and loses words
  where a window cuts a sentence.
- **`--transcript-mode clean`**, which drops hesitations and stutters.
- **Sentence cues from word timestamps (`-sp`)**, so each SRT cue is one
  sentence.

Backchannel sounds Cohere still writes down ("Mhm.") are removed in
`Transcriber.trimmingFillers`. Cohere doesn't report which language it heard.
The language check transcribes each excerpt with `-l auto` and reads the
result's language with NaturalLanguage, limited to the panel's languages.

Speech recognition invents dialogue when fed near-silence, so three guards sit in front of
it: a level gate per track, collapsing of repeated cues, and cross-track echo
suppression that drops any cue where the *other* track is much louder over the
same moment — which can never discard speech said while the other side was quiet.

One trap in the level gate: while a call app runs voice processing on the
built-in microphone (Safari/WebRTC, Teams, Zoom), other apps get the raw,
unamplified mic array — three channels, speech about 35 dB below normal. Such a
track is judged against its own room tone instead, lifted, and transcribed in the
language the other side was heard in.

Whisper's own language guess listens to a track's first 30 seconds only, which
on a call is hellos, waiting or silence; one German call came out Icelandic on
one side and Spanish on the other. CallScribe instead cuts each track's three
busiest 30-second stretches (most time within 20 dB of its loudest speech), checks
the language of each, and lets only the languages set in the panel
win. With a single language set, there is no guessing at all.

| Source | Role |
| --- | --- |
| `SystemAudioRecorder.swift` | Core Audio process tap |
| `MicRecorder.swift` | Microphone, separate track |
| `AudioPrep.swift` | Conversion, level analysis, normalization |
| `Transcriber.swift` | Cohere (CrispASR) or whisper.cpp, SRT parsing, echo suppression, merge |
| `Titler.swift` | Titles with the on-device Apple Intelligence model (macOS 26+) |
| `AudioCompressor.swift` | Raw .caf → AAC .m4a once transcribed |
| `SessionFolder.swift` | Folder names, titles, finding a session's audio |
| `ModelStore.swift` | Speech models: download, checksum, switching |
| `CallDetector.swift` | Spots other apps opening the microphone |
| `CallPrompt.swift` | The record / stop popup |
| `Updater.swift` | In-app updates (Sparkle), held back while recording |

Both speech engines are statically linked with their Metal shaders embedded,
and copied into the bundle:

- `whisper-cli` (2.9 MB), built by `vendor-whisper.sh`.
- `crispasr` (29 MB), built by `vendor-crispasr.sh` from a pinned commit. That
  script also fetches the Silero VAD model (885 KB, checksum pinned) into
  `vendor/models`.

So the app has no runtime dependency on Homebrew, ffmpeg or Python. The
finished bundle is 39 MB, most of it CrispASR.
