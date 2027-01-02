# Hex for iPhone

**Status:** Internal TestFlight app (`HEXMobile`), custom keyboard extension
(`HEXKeyboard`), and Live Activity + Control Center widget extension
(`HEXWidgets`). Dictation runs on the iPhone: Apple Speech on iOS 26+
(`SpeechTranscriber`, or `DictationTranscriber` for the languages it lacks),
FluidAudio Parakeet V2 (iOS 18+, English), and `SFSpeechRecognizer` before
iOS 26. The keyboard dictates by itself on iOS 26+ (in-keyboard dictation), or
over the shared App Group (`group.anomaly.hex.mobile`) in a warm session.
Audio never leaves the iPhone, and Hex removes each capture's file after
inference, cancellation, or failure.

This README is the map. Each area's detail lives in `docs/`, and the doc for
the area you touch is the spec for it.

## This fork

This fork (Hex Cloud) dictates only in the cloud, with your own key for one of two services, picked in Settings › Dictation:

- **OpenRouter** (the default), with any of its transcription models that keep no data, picked in the same card; the default model is Qwen3-ASR 1.7B.
- **MAI-Transcribe** (Microsoft's MAI-Transcribe-2.5 on Azure Speech, West US 2). Add a paid (S0) key and, optionally, a free (F0) key. Hex tries the free key first; once Azure says its monthly minutes are used up, Hex skips it until they refill and uses the paid key.

Hex keeps keys in the keychain the keyboard shares. The keyboard encodes each recording as Ogg Opus (24 kb/s) while you speak, sends it, and deletes it once transcribed ([privacy policy](PRIVACY.md)). Custom vocabulary goes to MAI as a phrase list, and **Censor swears** (off by default) has MAI write swears as asterisks. A language picked in Settings › Dictation language goes to OpenRouter as the language; on Automatic, Hex formats and translates in the language the service heard, or the keyboard's when it doesn't say. Styles, cleanup, word replacements and translation run on the transcript as usual.

First-run setup opens on the provider and key, and Continue waits for a key. Without a key, dictation doesn't start and says where to add one. While offline, the keyboard says so as you record. When a transcription fails for a reason that may pass (offline, rate limited, an outage or a timeout), the keyboard keeps the recording and shows Retry, also the next time it opens; a recording kept because you were offline is sent by itself once the connection returns, if the keyboard is open in the same field. A new dictation, the message's ✕ or an hour drops it. Links into the app use the `akelly-hex://` scheme.

Settings › Privacy › Share diagnostics controls keyboard memory reports and, on iOS 27 and later, crash and resource-limit reports. See the [privacy policy](PRIVACY.md).

Upstream's on-device engines stay in the source but are never used: `CloudDictation` turns off their settings at launch and hides them, including Live words and two-language dictation. Labs › Meetings is hidden too: it transcribes with dictation's engine, so its audio would leave the iPhone. The upstream docs below still describe those engines.

## Area docs

| Doc | What it covers |
| --- | --- |
| [`docs/onboarding-and-setup.md`](docs/onboarding-and-setup.md) | First run, the setup sheet, Full Access, opening Hex from the keyboard, cold start and the handoff |
| [`docs/keyboard.md`](docs/keyboard.md) | The full keyboard and dictation bar: the Hex key, auto-start, push to talk, autocorrect and the typing models, Learn how I type, Adaptive touch, Smart context autocorrect, swipe typing, languages and layouts, size and touch targets, iPhone Duo and iPad, emoji, the Dot Scope |
| [`docs/dictation.md`](docs/dictation.md) | Engines and speech models, warm sessions, styles and cleanup, dictation language, translation, live dictation (Live words), capture and audio, Action Button and Live Activity |
| [`docs/meetings.md`](docs/meetings.md) | Labs › Meetings: recording, transcripts, speaker labels, the files and the sync folder |
| [`docs/settings-and-home.md`](docs/settings-and-home.md) | Home's screen, the four Settings pages, the Labs list, and every `--snap-state` scene |
| [`docs/build-and-test.md`](docs/build-and-test.md) | Prerequisites, generating the project, the cleanup tagger's and the typing model's downloads, the emoji index, replaying real typing |
| [`docs/verification.md`](docs/verification.md) | What the simulator proves, what needs a physical iPhone, and the measured numbers behind each check |
| [`docs/releasing.md`](docs/releasing.md) | TestFlight releases: marketing version, App Store versions, tags and the Xcode Cloud workflow |
| [`docs/acknowledgements.md`](docs/acknowledgements.md) | Third-party data, models and their licences, shown in Settings › Acknowledgements |
| [`docs/typing-logs.md`](docs/typing-logs.md) | Record typing logs: files, NDJSON schema and events |
| [`docs/keyboard-research.md`](docs/keyboard-research.md) | Internal typing drills, zero-prose session drops, and public binary privacy gate |

## Layout

| Path | What's there |
| --- | --- |
| `HEXMobile/` | The containing app: Home, onboarding, Settings, the dictation controller |
| `HEXKeyboard/` | The keyboard extension, its dictation bar and in-keyboard dictation |
| `HEXShared/` | Shared by both: the full keyboard engine, layouts, typing models, cleanup, Dot Scope |
| `HEXActivity/`, `HEXWidgets/` | ActivityKit attributes and intents, the Live Activity and Control Center widgets |
| `HEXMobileTests/` | Unit tests, run with `xcodebuild test` |
| `benchmark/`, `scripts/` | Typing replays; build-time helpers for the emoji index and typing models |
| `ci_scripts/` | Xcode Cloud's post-clone step |

## Build and test

Prerequisites: Xcode 27+ and [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.46.0+.

```sh
cd ios
xcodegen generate
xcodebuild test -project HEXMobile.xcodeproj -scheme HEXMobile -destination "id=<SIM_UDID>"
```

No CI job compiles or tests the iOS targets, so these checks run only in a local
`xcodebuild test`. The emoji index files are generated and committed: after
changing `scripts/emoji-aliases-en.txt` or the sources, run
`scripts/build-emoji-data.py`.

What each run covers, and what needs a physical iPhone, is in
[`docs/build-and-test.md`](docs/build-and-test.md) and
[`docs/verification.md`](docs/verification.md).

## Docs

Change an area doc in the same commit as the behaviour it describes. Facts that
only apply to one area belong in that area's doc; this README stays a map.
