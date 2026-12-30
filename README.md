# Muesli for Apple Watch (`muesli-watchos`)

Apple Watch capture companion and shared protocol package for Muesli. The
Watch is a trusted, offline-capable capture edge; the paired iPhone remains
the sole local-inference host. All audio and transcripts stay on the user's
Apple devices — there is no server fallback.

See [`docs/architecture-2026-12.md`](docs/architecture-2026-12.md) for the
full protocol architecture, platform invariants, and December 2026 watchOS /
iOS SDK validation notes.

## Repository layout

| Path | What it is |
| --- | --- |
| `Package.swift` | Root SwiftPM manifest exporting the `WatchShared` library so companion repos (including `muesli-ios`) can depend directly on `https://github.com/Muesli-HQ/muesli-watchos.git`. |
| `Packages/WatchShared` | Platform-neutral Swift 6 package: versioned wire contracts (`WatchCaptureManifest`, `WatchAudioSegmentDescriptor`, `WatchTransferReceipt`, `WatchRemoteCommand`, `WatchRemoteCommandAck`, `WatchPhoneAvailability`, `WatchCaptureStatusUpdate`, `WatchSegmentReRequest`, `WatchResultSummary`, `WatchHistorySync`, `WatchSegmentTransferKey`), transport envelope/codec, capture + import reducers, orchestration sessions, SHA-256 integrity verification, and an in-memory mock transport hub. Zero UIKit/ASR/CloudKit/App-Group dependencies. |
| `MuesliWatch` | Single-target watchOS 10+ SwiftUI app: `MuesliWatchTheme`, continuous segmented AAC capture, Watch Connectivity bridge + background task handling, remote iPhone Mic control, record/history UI, and official Muesli assets. |
| `MuesliWatchHarness` | Minimal standalone iOS companion harness (this repo only): embeds `MuesliWatch` for isolated WatchConnectivity testing with durable staging, integrity receipts, dedupe, missing-segment repair, simulated remote-mic states, and serialized fake transcription. |
| `Tests/MuesliWatchTests` | watchOS unit tests (store durability, atomicity, pruning, protection class, recorder invariants). |
| `docs/architecture-2026-12.md` | Public architecture reference and December 2026 platform validation report. |
| `project.yml` | XcodeGen source of truth for `MuesliWatch.xcodeproj`. |

## Using `WatchShared` via Swift Package Manager

Add this repository as a SwiftPM package dependency and link the `WatchShared`
library product (Swift 6.0, `.watchOS(.v10)`, `.iOS(.v17)`, `.macOS(.v14)`):

```swift
dependencies: [
    .package(url: "https://github.com/Muesli-HQ/muesli-watchos.git", branch: "main")
],
targets: [
    .target(
        name: "YourTarget",
        dependencies: [
            .product(name: "WatchShared", package: "muesli-watchos")
        ]
    )
]
```

## Capture & protocol model

- **Audio format:** Mono AAC-LC `.m4a` (requested 16 kHz / 32 kbps; negotiated
  format persisted per segment), rotating every 5 minutes into a durable
  per-capture store under Application Support with
  `completeUntilFirstUserAuthentication` protection and atomic record writes.
- **Watch state machine:**
  `recording → queued → transferring → imported → transcribing → completed/failed`,
  idempotent under duplicate callbacks and process relaunches. Each finalized
  segment is dispatched once (tracked via `dispatchedSegmentIndices`) and
  relaunch reconciliation skips segments already in `WCSession.outstandingFileTransfers`.
- **iPhone import state machine:**
  `receiving → staged → queued → transcribing → completed/failed`, with
  `retryTranscription` to re-queue failed jobs whose segments remain staged.
  Staging requires `expectedSegmentCount > 0` with zero missing indices,
  byte-count + SHA-256 verification before acknowledgement, and durable audio
  deletion only after the Watch receives the `importComplete` receipt.
  Duplicate final manifests on already-staged or terminal jobs re-emit
  `importComplete` (plus cached terminal summary) so lost receipts converge
  without looping.
- **Remote iPhone Mic control:** Offered only when the iPhone publishes
  `WatchPhoneAvailability.canOfferRemoteMicrophone == true`. Start commands
  use reachable `sendMessage` with an explicit `WatchRemoteCommandAck` reply
  (never queued reliably offline) and `commandID` idempotency deduplication;
  stop/cancel commands fall back to `transferUserInfo` if reachability drops.
- **Watch Connectivity channels:** `sendMessageData` with compact binary
  `WatchFastFileFrame` (`MWF1`, up to 256 KiB) for sub-second reachable Quick
  Note segments with transparent fallback to `transferFile` for large/offline
  segments; `sendMessage` with `transferUserInfo` fallback for final manifests;
  `transferUserInfo` for receipts/results/history-sync/re-requests/fallback
  stop-cancel commands; `updateApplicationContext` for replaceable phone
  availability; and `sendMessage` (+ reply handler) for reachable remote
  commands.
- **Optional on-Watch local transcript:** `WatchCaptureManifest` supports
  optional `onWatchTranscript` and `onWatchEngineIdentifier` fields for local
  Quick Note transcription (either hybrid with audio segments or text-only
  with `expectedFinalSegmentCount == 0` and non-empty `onWatchTranscript`,
  while still blocking zero-segment manifests without a transcript from
  staging).
- **Watch history:** Up to 20 most recent Watch-originated captures (including
  remote iPhone captures via `WatchHistorySync` or individual `WatchResultSummary`
  upserts); `<= 600` transcript characters for quick notes; title, duration,
  word count, and status only for meetings.

## Build & test

Requirements: Xcode 26+, XcodeGen (`brew install xcodegen`), and a watchOS
simulator runtime (`xcodebuild -downloadPlatform watchOS`).

```sh
# 1. Protocol contracts, reducers, and end-to-end mock-transport flows
#    (runs on macOS, no simulator needed — root manifest and nested package)
swift test
swift test --package-path Packages/WatchShared

# 2. Generate the Xcode project (after any project.yml change)
xcodegen generate

# 3. Build the Watch app
xcodebuild -project MuesliWatch.xcodeproj -scheme MuesliWatch \
  -destination 'generic/platform=watchOS Simulator' build

# 4. Build the iOS companion harness (embeds MuesliWatch)
xcodebuild -project MuesliWatch.xcodeproj -scheme MuesliWatchHarness \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build

# 5. Run the Watch unit tests on a paired watchOS simulator
xcodebuild -project MuesliWatch.xcodeproj -scheme MuesliWatch \
  -destination 'platform=watchOS Simulator,name=Apple Watch Series 11 (46mm)' test
```

To exercise the standalone loop in simulators, launch `MuesliWatchHarness` on
an `iPhone 17 Pro` simulator paired with `Apple Watch Series 11 (46mm)` running
`Muesli`. Note that `WCSession.transferFile` reliability and data-protection
classes require paired **physical** hardware for final qualification.

## Design language & assets

`MuesliWatch/Theme/MuesliWatchTheme.swift` ports the dark palette, spacing,
and corner tokens from `muesli-ios`, and the Watch app icon and mark are
byte-identical copies of the official Muesli assets. Do not substitute
stock or redrawn brand assets.

## Status & release gate

- `WatchShared` is exported directly from the root `Package.swift` for
  consumption by `muesli-ios` alongside the embedded `MuesliWatch` target.
- `MuesliWatchHarness` remains available in this repository for isolated
  protocol and UI development without touching `muesli-ios`.
- **Hardware release gate (paired physical iPhone + Apple Watch):** 5-minute
  and 2-hour recordings with wrist lowered, phone absent/reconnected, process
  restarts, duplicate/reordered delivery, low storage, audio interruptions
  (calls/Siri), phone busy/unavailable, iOS transcription retry, remote iPhone
  Mic start/stop/cancel, and `completeUntilFirstUserAuthentication` file
  protection verification.
