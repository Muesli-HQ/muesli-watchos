# Muesli Apple Watch Architecture & Platform Validation (December 2026)

This document records the cross-device architecture for Muesli on Apple Watch
and the December 2026 platform validation against Xcode 27.3 (`WatchOS27.3.sdk`
and `iPhoneOS27.3.sdk`) and upstream Swift ASR ecosystems.

---

## 1. Core Architecture & Invariants

Muesli treats Apple Watch as an **offline-capable capture edge** and the paired
iPhone as the **sole local-inference host**. No audio or transcript leaves the
user's Apple devices.

### Package & Target Boundaries

- **`WatchShared` (root `Package.swift` & `Packages/WatchShared/Package.swift`):**
  Platform-neutral Swift 6 package (`.watchOS(.v10)`, `.iOS(.v17)`, `.macOS(.v14)`)
  containing versioned `Codable`, `Sendable`, `Equatable` contracts, property-list
  wire envelopes, pure capture/import reducers, orchestration sessions, SHA-256
  integrity verification, and an in-memory `MockWatchTransportHub`. Zero
  dependencies on UIKit, WatchKit, ASR frameworks, CloudKit, or App Groups.
- **`MuesliWatch`:** Single-target watchOS app (`WKApplication = true`) embedded
  inside its iOS companion (`MuesliWatchHarness` in this repo; `Muesli` /
  `MuesliDev` in `muesli-ios`), configured with `WKCompanionAppBundleIdentifier`
  matching the companion bundle ID, `<companionID>.watch*` bundle identifier,
  `WKRunsIndependentlyOfCompanionApp = true` for offline capture, and
  `UIBackgroundModes = ["audio"]`.

### Audio Capture & Delivery Pipeline

- **Format:** Mono AAC-LC `.m4a`, requesting 16 kHz / 32 kbps (~1.2 MB per
  5-minute segment; ~29 MB for a 2-hour meeting). Negotiated format parameters
  are persisted in each `WatchAudioSegmentDescriptor`.
- **Durability:** Segments and capture records live under Application Support
  with `completeUntilFirstUserAuthentication` data protection and atomic
  write-then-rename record persistence.
- **Channel taxonomy (`WCSession`):**
  - `sendMessageData` (`WatchFastFileFrame`, magic `MWF1`, up to 256 KiB ≈
    ~60s of 32 kbps AAC-LC): Zero-base64 binary fast path for small reachable
    segments, staging synchronously on iPhone and returning the
    `WatchTransferReceipt` envelope in `replyHandler`; transparently falls back
    to `transferFile` on any reachability error, failure, or oversized segment.
  - `transferFile`: Durable background channel for meeting segments, segments
    larger than 256 KiB, and any offline/fallback audio transfer, passed
    directly from durable Application Support URLs without temporary outbox
    duplication.
  - `transferUserInfo`: Durable, ordered control payloads — manifests (used as
    automatic fallback behind reachable `sendMessage`), receipts, status
    updates, missing-segment re-requests, terminal result summaries,
    `WatchHistorySync` batches, and fallback `.stopRecording`/`.cancelRecording`
    commands.
  - `updateApplicationContext`: Replaceable `WatchPhoneAvailability` readiness
    state.
  - `sendMessage` (+ `replyHandler`): Reachable-only immediate remote iPhone
    Mic commands, synchronous `WatchRemoteCommandAck` replies, and low-latency
    reachable manifest delivery (with `transferUserInfo` fallback).
- **Integrity & deletion invariant:**
  1. The Watch dispatches each finalized segment once (`dispatchedSegmentIndices`)
     and reconciles against `WCSession.outstandingFileTransfers` on relaunch
     (`WatchSegmentTransferKey`) to prevent duplicate enqueues.
  2. The iPhone stages each incoming `WCSessionFile` (or `WatchFastFileFrame`)
     into durable storage synchronously before returning from the delegate,
     then verifies byte count and SHA-256 against the descriptor before
     acknowledging.
  3. An import job becomes `.staged` only when `expectedSegmentCount > 0` and
     every index in `0..<expectedSegmentCount` is verified
     (`missingSegmentIndices.isEmpty`) — OR when the final manifest explicitly
     declares a valid text-only on-Watch capture (`expectedFinalSegmentCount == 0`
     with a non-empty trimmed `onWatchTranscript`). Zero-segment manifests
     without a local transcript still never stage or trigger audio deletion.
  4. The Watch deletes local audio **only** after receiving the durable
     `importComplete` receipt.
  5. If receipts or terminal summaries are lost in transit, a re-announced final
     manifest on an already `.staged`, `.queued`, `.transcribing`, or terminal
     job re-emits an accepted `importComplete` receipt (plus the cached terminal
     `WatchResultSummary` when terminal) without reopening the job, so the Watch
     converges and deletes local audio instead of looping.
  6. Failed iPhone import jobs whose segments remain staged can transition back
     to `.queued` via `WatchImportEvent.retryTranscription`, and a subsequent
     completed `WatchResultSummary` upgrades the Watch record from `.failed` to
     `.completed`.

### Remote iPhone Microphone Control

- The Watch offers the iPhone Mic source **only** when
  `WatchPhoneAvailability.canOfferRemoteMicrophone == true` (reachable,
  microphone authorized, idle coordinator, model ready, and able to start
  immediately).
- `.startRecording` commands are strictly immediate (`sendMessage` with
  `replyHandler`, never queued onto `transferUserInfo` if unreachable) and
  deduplicated on iPhone by `commandID`. The Watch enters `.recording` only
  after receiving `WatchRemoteCommandAck(accepted: true)`.
- `.stopRecording` and `.cancelRecording` try immediate `sendMessage` first and
  fall back to `transferUserInfo` if reachability drops, leaving the Watch UI
  truthful (prompting the user to check iPhone or the mirrored Live Activity).
- Watch history retains up to 20 most recent Watch-originated terminal captures
  (both `.watch` and `.watchRemoteIPhone`), bounded to 600 transcript characters
  for quick notes and metadata-only summaries for meetings, synchronized via
  `WatchResultSummary` or batch `WatchHistorySync` without ever pruning
  in-flight captures.

---

## 2. December 2026 Platform Validation

Findings verified directly against Xcode 27.3 (`WatchOS27.3.sdk`,
`iPhoneOS27.3.sdk`) and live upstream Swift package manifests/releases:

### On-Watch Local ASR Remains Unviable

| Framework / Engine | Dec 2026 Status on watchOS | Impact |
| --- | --- | --- |
| Apple `Speech.framework` (`SpeechAnalyzer`, `SpeechTranscriber`, `SFSpeechRecognizer`) | Absent from `WatchOS27.3.sdk` (present in `iPhoneOS27.3.sdk`). | No Apple local ASR API on Watch. |
| Apple `FoundationModels.framework` | Present in `WatchOS27.3.sdk`, but on-device `SystemLanguageModel` is `@available(watchOS, unavailable)`. Only cloud-routed `PrivateCloudComputeLanguageModel` exists. | Neither local nor speech-to-text. |
| `FluidAudio` (`v0.18.8`) | Declares `.macOS(.v14), .iOS(.v17), .visionOS(.v2), .tvOS(.v17)` — no watchOS target. | Remains iPhone-only. |
| `MLX Swift` (`ml-explore/mlx-swift`) | No watchOS support; `Metal.framework` is absent from `WatchOS27.3.sdk`. | Remains iPhone/macOS-only. |
| `WhisperKit` (`v1.2.0`) & `whisper.cpp` | `WhisperKit` builds for watchOS (`tiny.en` only via CoreML/ANE); `whisper.cpp` dropped watchOS from its xcframework script (`#3388`). | watchOS process jetsam ceilings (~150–300 MB, no `increased-memory-limit`), thermal throttling, battery drain, and `tiny`-only accuracy cannot support multi-minute notes or 2-hour meetings. |

**Conclusion:** Late-2026 production Apple Watch dictation and meeting apps
converged on the exact architecture Muesli uses: **16 kHz mono AAC segmented
capture on Watch + final manifest + durable receipt + paired-iPhone local
transcription**. Keep all ASR dependencies and model weights out of
`MuesliWatch`.

### watchOS Background Audio Recording (watchOS 10–27)

- **`UIBackgroundModes = ["audio"]` is mandatory** on the Watch app so a
  foreground-started capture continues uninterrupted when the wrist lowers or
  the display dims.
- **`WKExtendedRuntimeSession` and `HKWorkoutSession` remain inappropriate:**
  `WKExtendedRuntimeSession` is restricted to mindfulness, self-care, physical
  therapy, and smart-alarm use cases, and repurposing `HKWorkoutSession` for a
  general audio recorder violates App Store Review Guideline 2.5.1.
- **Seamless 5-minute segment rotation:** Keeping a single continuous
  `AVAudioEngine` input tap active and swapping the underlying `.m4a`
  `AVAudioFile` on a serial write queue avoids stopping/restarting audio I/O or
  losing background audio assertions while the wrist is down.
- **Interruption resilience:** Observing `AVAudioSession.interruptionNotification`,
  `routeChangeNotification`, and `mediaServicesWereResetNotification` ensures
  phone calls or Siri seal the active segment durably on `.began` and resume
  cleanly onto the next segment index on `.ended` (`.shouldResume`).

### WatchConnectivity Wake & Packaging Notes

- **Target embedding:** `WKWatchOnly = true` marks a Watch app as standalone and
  breaks `WCSession` companion linking (`WCErrorCodeWatchAppNotInstalled`).
  Embedded companions must omit `WKWatchOnly`, set
  `WKCompanionAppBundleIdentifier` on the Watch target (not the iOS target),
  and set `WKRunsIndependentlyOfCompanionApp = true` to preserve offline capture.
- **Watch background delivery:** Adding `.backgroundTask(.watchConnectivity)` to
  the Watch `App` prevents watchOS from suspending before
  `WCSession.default.hasContentPending` drains incoming receipts and summaries.
- **iPhone wake behavior:** Incoming `transferFile` and `transferUserInfo`
  deliveries wake a suspended iOS app in the background (not a user force-quit
  app). The iOS app activates `WCSession` immediately at launch, stages files
  synchronously in the delegate, and uses `beginBackgroundTask` for bounded
  post-staging follow-up.

### Remote iPhone Mic & iOS 26 Background Execution

- **Hard iOS background mic rule:** Even when `WCSession.sendMessage` wakes a
  reachable iPhone app in the background, iOS rejects
  `AVAudioSession.setActive(true)` for `.record`/`.playAndRecord` unless the
  iPhone app is foreground `.active` or an existing standby audio session (such
  as Muesli's `KeyboardSessionKeeper`) is already running.
  `WatchPhoneAvailability.microphoneReadiness == .ready` is strictly gated on
  that condition.
- **iOS 26 `BGContinuedProcessingTask`:** Introduces system-managed background
  continuation with progress UI (Dynamic Island / Live Activity) for long-running
  **user-initiated foreground** workloads such as transcribing a 2-hour meeting
  after the user backgrounds the app. Because `BGContinuedProcessingTask` must
  begin from a foreground user action, background WatchConnectivity-woken
  imports continue to stage via `beginBackgroundTask` and drain on foreground
  activation (where heavy transcription can opt into
  `BGContinuedProcessingTask`).

### watchOS 26 / 27 Companion UX Opportunities

- **Smart Stack Live Activity Mirroring (`supplementalActivityFamilies([.small])`):**
  Starting Muesli's iOS Live Activity on remote-started captures automatically
  mirrors compact recording status and an iPhone-side `LiveActivityIntent` Stop
  button onto the Watch Smart Stack — providing a reliable stop surface even if
  Watch app reachability drops.
- **`ControlWidget` + Action Button (`@available(watchOS 26.0, *)`):**
  A `ControlWidgetButton` backed by an `openAppWhenRun = true` App Intent lets
  users bind Apple Watch Ultra's Action Button or Control Center directly to
  starting a Muesli voice note or meeting (planned v1.1).
- **Double Tap (`handGestureShortcut(.primaryAction)`, watchOS 11+):**
  Hands-free start/stop for quick voice notes, while keeping long meetings
  protected behind an explicit stop confirmation to avoid sleeve-touch stops.

---

## 3. Physical-Device Qualification Checklist

Because `WCSession.transferFile` transport dynamics, background audio
assertions, and `completeUntilFirstUserAuthentication` file protection are not
fully emulated on simulators, release sign-off requires paired physical devices
covering:

1. 5-minute quick note and 2-hour meeting recordings with wrist lowered across
   multiple 5-minute rotation seams.
2. Phone-absent offline capture followed by reconnect, ordered staging, receipt
   acknowledgement, and single local audio deletion.
3. Process termination and relaunch mid-recording and mid-transfer on both
   Watch and iPhone (verifying no duplicate `transferFile` queues).
4. Duplicate, reordered, and lost-receipt delivery convergence.
5. Audio interruptions (incoming phone call, Siri) sealing segments without
   audio loss.
6. Low storage / low battery warnings without silent recording termination.
7. Remote iPhone Mic capture across ready, busy, background-unavailable, and
   mid-recording reachability-drop states (plus Smart Stack Live Activity Stop).
8. iPhone transcription failure followed by iOS Retry converging to `.completed`
   on both iPhone and Watch.
