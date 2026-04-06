# Streaming Dictation for FluidVoice

## What This Is

FluidVoice currently works in batch mode: you hold a hotkey, speak, release,
and then the transcribed text appears in the target application. This works
well but feels disconnected -- you're speaking into a void and hoping the
result looks right.

This change adds **real-time streaming dictation**. Text appears in the target
app as you speak, similar to macOS built-in dictation. You can see your words
forming in real time, catch mistakes as they happen, and stop when you're done
without waiting for a separate transcription step.

Four dictation styles are provided. The user picks one in Preferences and it
applies to all future dictation sessions:

- **Classic** -- the original batch behavior. Default for all existing users.
  Nothing changes unless you opt in.
- **Live** -- text streams into the target app in real time with no AI
  processing. What you say is what you get, as fast as the speech model can
  produce it.
- **Live + AI Correction** -- text streams in raw during recording, then the
  entire block is sent through the AI pipeline for correction when you stop.
  The streamed text is replaced in-place with the corrected version.
- **Live + Sentence AI** -- text streams in real time, and each sentence is
  independently sent to the AI for correction as you speak. You see sentences
  refining themselves in the background without waiting until the end.

## How It Works

### The core problem

Getting text into another application in real time is harder than it sounds on
macOS. There is no public API that says "insert this text at the cursor in the
frontmost app." Instead, we have to use accessibility APIs or simulate
keystrokes, each with tradeoffs.

### Text insertion

The system probes the target text field at the start of each session to
determine what it supports:

1. **AX select-and-replace** (best) -- if the text field supports setting
   `kAXSelectedTextRangeAttribute` and `kAXSelectedTextAttribute`, we can
   select a range and replace it with new text. This is clean, atomic, and
   works in most Cocoa text fields (Notes, TextEdit, Safari, etc.).

2. **AX value rewrite** (fallback) -- if the field supports setting
   `kAXValueAttribute` but not the selection attributes, we read the entire
   field value, modify it in memory, and write it back.

3. **CGEvent backspace + retype** (last resort) -- if neither AX path works,
   we simulate backspace keystrokes to erase the previous text, then simulate
   typing the new text via CGEvent unicode insertion. This works more broadly
   but is visually noisy and fragile.

If a method fails three times consecutively, the system automatically
downgrades to the next tier for the rest of the session.

```mermaid
flowchart TD
    Start["Session starts"] --> Probe["Probe target field"]
    Probe --> CheckAX{"AX select range<br/>+ set text?"}
    CheckAX -->|Yes| AXReplace["Use AX select-and-replace"]
    CheckAX -->|No| CheckValue{"AX set value?"}
    CheckValue -->|Yes| AXValue["Use AX value rewrite"]
    CheckValue -->|No| CGEvent["Use CGEvent backspace + retype"]

    AXReplace -->|"3 failures"| AXValue
    AXValue -->|"3 failures"| CGEvent
```

### Streaming architecture

A new `StreamingInsertionService` orchestrates each streaming session. It is a
state machine with five states:

```mermaid
stateDiagram-v2
    [*] --> idle
    idle --> preparing: start()
    preparing --> streaming: element captured
    preparing --> idle: cancel() or stop()
    streaming --> finalizing: stop()
    streaming --> cancelling: cancel()
    finalizing --> idle: reset()
    cancelling --> idle: text removed
```

When recording starts in a live mode:

1. The service captures the target app's PID, finds the focused text element
   via accessibility, records the cursor position as an insertion anchor, and
   probes the element's capabilities.
2. It subscribes to `ASRService.partialTranscription` (which already exists
   and already publishes the full cumulative transcription text on every speech
   model update).
3. On each update, it replaces the previously inserted text with the new
   transcription using the insertion method determined in step 1. Updates
   are debounced and coalesced to avoid redundant replacements.
4. When the user stops recording, it transitions to finalizing, waits for any
   in-flight insertion to complete, then either keeps the raw text (Live mode)
   or replaces it with the AI-corrected version (Live + AI / Live + Sentence
   AI).

All accessibility work runs off the main thread via `Task.detached`. Published
state lives on `@MainActor`. The two never cross synchronously.

```mermaid
sequenceDiagram
    participant User
    participant CV as ContentView
    participant SIS as StreamingInsertionService
    participant ASR as ASRService
    participant TS as TypingService
    participant App as Target App

    User->>CV: Hold hotkey
    CV->>ASR: start()
    CV->>SIS: start(subscribingTo)
    SIS->>TS: getFocusedTextElement()
    TS-->>SIS: AX element + cursor pos
    SIS->>TS: probeStreamingCapability()
    TS-->>SIS: axSelectAndReplace

    loop Each partial transcription
        ASR-->>SIS: "Hello"
        SIS->>TS: streamingSelectAndReplace()
        TS->>App: AX write
        ASR-->>SIS: "Hello world"
        SIS->>TS: streamingSelectAndReplace()
        TS->>App: AX write
    end

    User->>CV: Release hotkey
    CV->>SIS: stop()
    SIS-->>CV: streamed text
    CV->>ASR: stop()
    ASR-->>CV: final transcription

    alt Live + AI mode
        CV->>CV: processTextWithAI()
        CV->>SIS: replaceAllInsertedText()
        SIS->>TS: streamingSelectAndReplace()
        TS->>App: AX write (corrected)
    end

    CV->>SIS: reset()
```

### Interference handling

If the user switches apps during recording, the service pauses insertion and
buffers incoming text. When the target app regains focus, insertion resumes
with a fresh element capture.

If the user moves their cursor or makes a selection within the target app
(detected via cursor position drift exceeding a tolerance of 4 UTF-16 units),
the service splits the session. The text already inserted is committed and
left in place, and a new segment begins from the current cursor position.
A 0.5-second cooldown prevents rapid cascading splits. This prevents
corruption when the user interacts with the target field mid-dictation.

### Sentence pipeline

For the Live + Sentence AI mode, a separate `SentencePipelineService` (an
actor) handles sentence boundary detection and per-sentence LLM enhancement:

```mermaid
flowchart LR
    subgraph "Streaming Input"
        A["Partial transcription"] --> B["NLTokenizer<br/>sentence split"]
    end
    subgraph "Stability Tracking"
        B --> C{"Same text<br/>3 updates?"}
        C -->|"Yes + not last"| D["Commit sentence"]
        C -->|No| E["Keep pending"]
        F["Silence > 0.8s"] -->|"Min length met"| D
    end
    subgraph "LLM Enhancement"
        D --> G["Queue for LLM"]
        G --> H["Enhanced text"]
    end
    subgraph "Output"
        H --> I["Reconstruct:<br/>enhanced + raw + tail"]
        E --> I
        I --> J["Replace in target app"]
    end
```

1. It tokenizes the streaming transcription using `NLTokenizer(.sentence)`
   from Apple's Natural Language framework.
2. It tracks sentence stability -- a sentence is committed for AI
   enhancement after it has remained unchanged across 3 consecutive
   transcription updates AND is not the last pending segment (which may
   still be growing). Silence detection (0.8 seconds of low audio level)
   can also force-commit pending segments that meet a minimum length,
   regardless of stability count.
3. Committed sentences are dispatched to the LLM (up to 2 concurrently,
   configurable via `SentencePipelineService.Config`).
4. When enhancement completes, the service reconstructs the full text
   (enhanced sentences + raw pending text) and the streaming insertion
   service replaces the displayed text.

### Settings and UI

The dictation style picker lives in Preferences under the existing Options
section, next to Text Insertion Mode. It uses a standard menu-style picker.
Modes that require AI show an annotation if no AI provider is configured.
If the selected speech model doesn't support streaming (e.g., Whisper
variants), the effective style falls back to Classic. The UI shows an inline
note when this fallback is active.

The setting persists via UserDefaults and is included in backup/restore.

### What's not changed

The classic dictation flow is completely untouched. All new code is behind
`if effectiveDictationStyle.isLive { ... }` branching. Existing users see zero
behavior change unless they explicitly switch to a live mode in Preferences.

---

## Implementation Reference

The remainder of this document is a technical reference for developers working
on this code.

### New files

| File | Lines | Purpose |
|------|-------|---------|
| `Sources/Fluid/Services/StreamingInsertionService.swift` | ~970 | Core orchestrator. State machine, text tracking, insertion dispatch, session splitting, interference detection, dual-backend routing. |
| `Sources/Fluid/Services/SentencePipelineService.swift` | ~475 | Actor for sentence boundary detection, stability tracking, per-sentence LLM enhancement. |
| `Sources/Shared/IMKIPCConstants.swift` | ~55 | Shared IPC constants for future IMKit integration. |
| `Sources/Fluid/Services/InputMethodInstaller.swift` | ~145 | Auto-installer for the companion input method (future). |
| `FluidVoiceIM/AppDelegate.swift` | ~35 | IMKit input method server initialization (future). |
| `FluidVoiceIM/FluidVoiceInputController.swift` | ~415 | IMKit input controller with marked text support (future). |
| `FluidVoiceIM/IMCoordinator.swift` | ~100 | Server-scoped notification coordinator (future). |
| `FluidVoiceIM/Info.plist` | ~80 | Input method bundle configuration (future). |
| `Tests/.../StreamingDictationTests.swift` | ~255 | Integration tests for settings, lifecycle, sentence detection. |
| `Tests/.../IMKitIntegrationTests.swift` | ~250 | Integration tests for IPC constants, installer, backend. |

### Modified files

| File | Nature of change |
|------|------------------|
| `Sources/Fluid/Services/TypingService.swift` | Added streaming-safe insertion primitives (`streamingSelectAndReplace`, `streamingSendBackspaces`, `streamingInsertText`, `getInsertionPoint`, `probeStreamingCapability`), `StreamingCapability` enum, `@unchecked Sendable`. Made `getFocusedTextElement()` internal. |
| `Sources/Fluid/Persistence/SettingsStore.swift` | Added `DictationStyle` enum (4 cases), `dictationStyle` property with UserDefaults persistence, `effectiveDictationStyle` computed property that gates on model streaming capability. |
| `Sources/Fluid/Persistence/BackupService.swift` | Added `dictationStyle` to backup payload (backward-compatible optional field). |
| `Sources/Fluid/UI/SettingsView.swift` | Added dictation style picker and input method onboarding prompt. |
| `Sources/Fluid/Services/AppServices.swift` | Added `StreamingInsertionService`, `SentencePipelineService`, and dedicated `TypingService` for streaming. |
| `Sources/Fluid/ContentView.swift` | Wired streaming at all dictation entry points (start, stop, cancel). Added `stopAndProcessLiveDictation()`. Added cancel handler for IMKit Escape key. |
| `Sources/Fluid/Analytics/AnalyticsEvent.swift` | Added 4 streaming analytics events. |
| `Fluid.xcodeproj/project.pbxproj` | Added `FluidVoiceIM` target, `Sources/Shared` group, framework references, build configurations. Updated mcp-swift-sdk dependency. |

### Key design decisions

**Separate TypingService instance.** Streaming uses its own `TypingService`
(created in `AppServices`) rather than the one owned by `ASRService`. This
avoids contention with the `isCurrentlyTyping` guard and the clipboard
semaphore that the batch path uses.

**No clipboard usage.** All streaming insertion methods bypass the clipboard
entirely. They use direct AX attribute setting or CGEvent unicode posting.
This avoids conflicts with the user's clipboard and eliminates the
pasteboard semaphore bottleneck.

**desiredText vs appliedText.** The service tracks what it wants to display
(`desiredText`) separately from what it has confirmed is in the target field
(`appliedText`). `appliedText` is only updated after a successful insertion.
This prevents drift when insertions fail.

**Committed prefix for session splitting.** When interference is detected,
the full transcription text at that moment becomes `committedPrefix`. All
subsequent segment extraction uses prefix-matching against this snapshot.
A longest-common-prefix fallback handles cases where the ASR retroactively
revises earlier text.

**effectiveDictationStyle.** The user-facing setting is `dictationStyle`.
The runtime uses `effectiveDictationStyle`, which gates live modes on the
selected speech model's streaming capability. If the model doesn't support
streaming, the effective style silently falls back to Classic.

**@MainActor + Task.detached pattern.** `StreamingInsertionService` is
`@MainActor` for its `@Published` state. All AX/typing work runs in
`Task.detached` closures on the cooperative thread pool. State updates
from detached tasks use `await MainActor.run {}`. No `DispatchQueue.sync`
from `@MainActor` (deadlock risk).

### IMKit input method (future work)

The branch includes a companion `FluidVoiceIM.app` input method that would
enable streaming dictation in terminals and all other apps via the
`NSTextInputClient` marked text protocol (`setMarkedText` / `insertText`).
This is the same mechanism macOS built-in dictation uses.

The input method is architecturally complete: it has a full IMKit controller
with transparent pass-through, IPC via shared plist and
`DistributedNotificationCenter`, dual-mode routing in
`StreamingInsertionService`, auto-installation, and edge case handling.

However, **macOS 26 (Tahoe) requires Developer ID signing and notarization**
for input methods to register with the Text Input Source framework. Without
this, `TISRegisterInputSource` returns success but the input method never
appears in System Settings. This was confirmed through extensive testing,
including an A/B comparison with a notarized third-party input method.

This work is included in the branch as a separate commit and can be activated
once Developer ID signing is available. The streaming dictation feature works
fully without it, using the AX/CGEvent insertion path.

### Testing

The integration tests cover:

- `DictationStyle` enum: default value, persistence round-trip, raw value
  stability, computed properties (`isLive`, `usesAI`)
- `StreamingInsertionService` lifecycle: idle state, cancel/stop while idle
- `NLTokenizer` sentence boundary detection with various inputs
- `SentencePipelineService` lifecycle: start, feed, stability tracking, reset
- IMKit IPC constants consistency and plist round-trip
- `InputMethodInstaller` path computation
- `InsertionBackend` enum and notification name uniqueness

End-to-end testing of the actual text insertion requires accessibility
permissions and a running target app, which is not automatable in CI. Manual
testing was performed in Notes.app (AX path) and iTerm2 (CGEvent fallback).
