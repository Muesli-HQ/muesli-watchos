# Muesli for Apple Watch (muesli-watch)

First-draft Apple Watch capture app for Muesli. The Watch is a trusted,
offline-capable capture edge; the paired iPhone remains the local-inference
host. All audio and transcripts stay within the user's Apple devices —
there is no server fallback.

The authoritative plan is
[`Context/handoff-2026-07-29-muesli-watch-local-inference.md`](Context/handoff-2026-07-29-muesli-watch-local-inference.md);
its "Key Decisions" are locked.

## Repository layout

| Path | What it is |
| --- | --- |
| `Packages/WatchShared` | Platform-neutral Swift package: versioned wire contracts (`WatchCaptureManifest`, `WatchAudioSegmentDescriptor`, `WatchTransferReceipt`, `WatchRemoteCommand`, `WatchPhoneAvailability`, `WatchResultSummary`), transport envelope/codec, capture + import reducers, orchestration sessions, SHA-256 integrity, and an in-memory mock transport hub. No UIKit/FluidAudio/WhisperKit/CloudKit/TelemetryDeck/App-Group dependencies. |
| `MuesliWatch` | watchOS 10 SwiftUI app: MuesliTheme port, durable segmented AAC capture, Watch Connectivity bridge, record/history UI, official Muesli assets. |
| `MuesliWatchHarness` | Minimal iOS companion app (this repo only): durable staging, integrity receipts, dedupe, missing-segment repair, serialized **fake** transcription, availability context. Lets the full loop run end to end without modifying `muesli-ios`. |
| `Tests/MuesliWatchTests` | watchOS unit tests (store durability, atomicity, pruning, protection class). |
| `project.yml` | XcodeGen source of truth for `MuesliWatch.xcodeproj`. |

## Capture model

- Mono AAC-LC `.m4a`, requested 16 kHz / 32 kbps; the negotiated format is
  persisted per segment. Segments rotate every 5 minutes and are written
  straight into a durable per-capture store.
- Files live under Application Support with
  `completeUntilFirstUserAuthentication` protection. Record writes are
  atomic (write-then-rename).
- Watch capture state machine:
  `recording → queued → transferring → imported → transcribing → completed/failed`,
  idempotent under duplicate callbacks and relaunches. A relaunch with a
  half-finished recording finalizes to the durable segments and queues them.
- Watch Connectivity channels: `transferFile` for audio, `transferUserInfo`
  for manifests/receipts/results/re-requests/fallback commands,
  `updateApplicationContext` for replaceable phone availability,
  `sendMessage` only for reachable-time acknowledgements.
- The iPhone stages incoming temporary files durably **before** returning
  from the delegate, verifies byte count + SHA-256 before acknowledging,
  and never transcribes before all expected segments are present.
- Watch audio is deleted **only** after the iPhone's durable import
  receipt; duplicate retransfers dedupe on the iPhone.
- Watch history: 20 most recent Watch-originated captures; ≤600 transcript
  characters for quick notes; title/duration/word count/status for meetings.
- Low storage/battery produces warnings only — recording never stops
  silently (2-hour meetings are the qualification envelope; beyond that is
  best effort).

## Build & test

Requirements: Xcode 26+, XcodeGen (`brew install xcodegen`), a watchOS
simulator runtime (`xcodebuild -downloadPlatform watchOS`).

```sh
# 1. Protocol contracts, reducers, and end-to-end mock-transport flows
#    (runs on macOS, no simulator needed)
swift test --package-path Packages/WatchShared

# 2. Generate the Xcode project (after any project.yml change)
xcodegen generate

# 3. Build the Watch app
xcodebuild -project MuesliWatch.xcodeproj -scheme MuesliWatch \
  -destination 'generic/platform=watchOS Simulator' build

# 4. Build the iOS companion harness
xcodebuild -project MuesliWatch.xcodeproj -scheme MuesliWatchHarness \
  -destination 'generic/platform=iOS Simulator' build

# 5. Run the Watch unit tests on a watchOS simulator
xcodebuild -project MuesliWatch.xcodeproj -scheme MuesliWatch \
  -destination 'platform=watchOS Simulator,name=Apple Watch Series 11 (42mm)' test
```

To see the full loop: run `MuesliWatchHarness` on an iPhone simulator and
`Muesli` on a paired Watch simulator, record on the Watch, and watch the
capture stage, verify, and transcribe (fake) on the phone.

## Design language & assets

The Watch UI ports `Shared/MuesliTheme.swift` from `muesli-ios` (dark
values, identical hex/spacing/corner tokens) as
`MuesliWatch/Theme/MuesliWatchTheme.swift`. The app icon and
`MuesliAppIcon` image are byte-identical copies of the official assets in
`muesli-ios`. **Do not** add generated, stock, or redrawn Muesli brand
assets; copy from `muesli-ios` or flag the gap.

## Status and next steps

This is the first draft: `muesli-ios` is untouched and consumed only as a
read-only reference. Later phases (per the handoff):

1. Integrate the real iPhone receiver into `muesli-ios` (shared package or
   coordinated PR) — the harness then goes away.
2. Replace `FakeTranscriptionService` with the real FluidAudio pipeline,
   serialized behind the iPhone's recorder/transcriber/model arbitration.
3. Implement iPhone Mic remote control (contracts are already in
   `WatchShared`).
4. Release gate: paired **physical** devices — 5-minute and 2-hour
   recordings, wrist lowered, phone absent/reconnected, process restarts,
   duplicate/reordered delivery, low storage, interruptions, phone busy,
   model failure. Data-protection classes are not emulated by the watchOS
   simulator and must be verified on hardware.
