# IMKit Input Method Plan

**Version:** 0.2
**Date:** 2026-04-06
**Status:** Planning
**Branch:** `streaming-dictation` (extends existing streaming work)
**Companion to:** `docs/STREAMING-DICTATION-PLAN.md`
**Estimated total effort:** 12-18 hours
**Dependencies:** Xcode 16+, macOS 15+ SDK, Swift 5.9+, streaming dictation (SD-01 through SD-12)

---

## Problem

FluidVoice's streaming dictation uses AX APIs (`kAXSelectedTextRangeAttribute`,
`kAXSelectedTextAttribute`) or CGEvent backspace+retype to insert text in real
time. This works well in Cocoa text fields (Notes, TextEdit, Safari) but
**fails in terminals** (iTerm2, Terminal.app, Ghostty, Warp) because:

1. Terminals don't expose settable AX text attributes — capability probing
   returns `.cgEventOnly`.
2. The CGEvent backspace+retype fallback is destructive and stateless — it
   can't verify what it deleted, and any desync (tab-completion, user typing,
   readline history) corrupts the text.
3. CGEvent-injected characters bypass `NSTextInputClient`, so terminals
   receive raw keystrokes instead of composition events — newlines execute
   commands, tabs trigger completion.

macOS built-in dictation solves this by operating as a **system input method**
that uses the `NSTextInputClient` protocol (`setMarkedText` / `insertText`).
Every app that accepts keyboard input implements this protocol — including all
terminals. This is the only cross-app mechanism that supports provisional
(underlined) text with clean replacement.

## Solution

Create a companion **Input Method Kit (IMKit)** input method app
(`FluidVoiceIM.app`) that FluidVoice controls via IPC. When the IM is active:

1. Partial transcription updates appear as **marked text** (underlined,
   provisional) — the standard macOS composition UX.
2. Finalized text is **committed** via `insertText` — replaces marked text
   cleanly.
3. Normal typing passes through transparently when not dictating.
4. Works in **every app** that supports input methods (all terminals, all
   text editors, browsers, Electron apps).

The existing AX/CGEvent path remains as a **fallback** for users who haven't
installed/enabled the IM.

---

## Architecture Overview

```
FluidVoice.app (main app — existing)
│
├── ASRService.partialTranscription (publisher)
├── StreamingInsertionService (existing — gains new insertion backend)
│   ├── Backend A: TypingService AX/CGEvent (existing, fallback)
│   └── Backend B: IMKit IPC (NEW, primary when IM active)
│       ├── Writes transcription to shared plist file (atomic writes)
│       └── Posts DistributedNotification for state changes
│
└── InputMethodInstaller (NEW — auto-install + onboarding)
    ├── Copies FluidVoiceIM.app to ~/Library/Input Methods/
    ├── Calls TISRegisterInputSource
    └── Guides user to enable in System Settings

FluidVoiceIM.app (NEW — input method, ~/Library/Input Methods/)
│
├── AppDelegate + IMKServer (posts `imReady` on launch)
├── IMCoordinator (singleton — owns IPC notification observers)
│   ├── Tracks activeController (set/cleared by activate/deactivateServer)
│   ├── Routes transcription updates to active controller
│   └── Ignores updates when no active controller (posts clientDeactivated)
│
├── FluidVoiceInputController: IMKInputController
│   ├── handle(_:client:) → returns false when not dictating (transparent)
│   ├── recognizedEvents(_:) → declares .keyDown
│   ├── commitComposition(_:) → commits marked text on user action
│   ├── inputControllerWillClose() → cleanup
│   ├── Reads transcription from shared plist (via coordinator)
│   ├── Calls client.setMarkedText() for provisional text
│   ├── Calls client.insertText() to commit final text
│   └── Calls client.setMarkedText("", ...) to cancel
│
└── Info.plist (InputMethodConnectionName, InputMethodServerControllerClass,
    LSBackgroundOnly, tsInputMethodCharacterRepertoireKey, TISIntendedLanguage,
    tsInputMethodIconFileKey)
```

### IPC Protocol

**Direction: Main App → IM**

All notifications are posted with `deliverImmediately: true` to bypass
notification coalescing and ensure timely delivery.

| Signal | Mechanism | Data |
|--------|-----------|------|
| Dictation started | DistributedNotification `com.fluidvoice.im.dictationStarted` | — |
| Transcription update | DistributedNotification `com.fluidvoice.im.transcriptionUpdated` | Plist file contains `partialText` (String) |
| Segment commit | DistributedNotification `com.fluidvoice.im.segmentCommit` | Plist file contains `commitText` (the text to commit) and `partialText` (the uncommitted tail for the next `setMarkedText`). Example: full transcription is "Hello world. This is new", sentence "Hello world. " is committed → `commitText="Hello world. "`, `partialText="This is new"`. The IM calls `insertText(commitText)` then `setMarkedText(partialText)`. |
| Dictation stopped | DistributedNotification `com.fluidvoice.im.dictationStopped` | Plist file contains `finalText` (the uncommitted tail to commit as final text, NOT the full session transcript). |
| Dictation cancelled | DistributedNotification `com.fluidvoice.im.dictationCancelled` | — |

**Shared state file:** `~/Library/Application Support/FluidVoice/im-state.plist`

Written using `NSDictionary.write(toFile:atomically:true)` for crash-safe
atomic writes.

```xml
<dict>
    <key>partialText</key>
    <string>hello world this is</string>
    <key>commitText</key>
    <string></string>
    <key>finalText</key>
    <string></string>
    <key>isDictating</key>
    <true/>
    <key>timestamp</key>
    <real>1712345678.123</real>
</dict>
```

**Direction: IM → Main App**

All notifications are posted with `deliverImmediately: true`.

| Signal | Mechanism | Purpose |
|--------|-----------|---------|
| IM ready | DistributedNotification `com.fluidvoice.im.ready` | Confirms IM is running and can accept commands. Posted from `AppDelegate.applicationDidFinishLaunching`, NOT from controller init. |
| Client deactivated | DistributedNotification `com.fluidvoice.im.clientDeactivated` | User switched apps or typed during dictation (commitComposition) — main app triggers session split |
| Cancel requested | DistributedNotification `com.fluidvoice.im.cancelRequested` | User pressed Escape during dictation — main app cancels recording. Distinct from Main→IM `dictationCancelled`. |
| Secure field detected | DistributedNotification `com.fluidvoice.im.secureFieldDetected` | Password/secure field focused — main app pauses insertion, buffers text |
| Secure field cleared | DistributedNotification `com.fluidvoice.im.secureFieldCleared` | Secure field lost focus — main app resumes insertion |

### Activation Model

The IM is **always active** once enabled. When not dictating, `handle(_:client:)`
returns `false` for every event — keystrokes pass through transparently. The
user's typing experience is identical to having no custom input method. The IM
only intercepts events during active dictation (to consume hotkeys like Escape
for cancel).

### Server-Scoped Coordinator (IMCoordinator)

Multiple `FluidVoiceInputController` instances can exist (one per client
application or activation). IPC observation (DistributedNotification observers)
lives in a **singleton coordinator** at the server level, NOT in each controller.

```swift
// IMCoordinator.swift (singleton, server-level)
class IMCoordinator {
    static let shared = IMCoordinator()

    /// The currently active controller (set in activateServer, cleared in deactivateServer).
    weak var activeController: FluidVoiceInputController?

    private init() {
        setupNotificationObservers()
    }

    private func setupNotificationObservers() {
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(handleDictationStarted),
                        name: FluidVoiceIMIPC.dictationStarted, object: nil)
        dnc.addObserver(self, selector: #selector(handleTranscriptionUpdated),
                        name: FluidVoiceIMIPC.transcriptionUpdated, object: nil)
        dnc.addObserver(self, selector: #selector(handleSegmentCommit),
                        name: FluidVoiceIMIPC.segmentCommit, object: nil)
        dnc.addObserver(self, selector: #selector(handleDictationStopped),
                        name: FluidVoiceIMIPC.dictationStopped, object: nil)
        dnc.addObserver(self, selector: #selector(handleDictationCancelled),
                        name: FluidVoiceIMIPC.dictationCancelled, object: nil)
    }

    @objc private func handleDictationStarted(_ notification: Notification) {
        guard let controller = activeController else { return }
        controller.dictationDidStart()
    }

    @objc private func handleTranscriptionUpdated(_ notification: Notification) {
        guard let controller = activeController else { return }
        controller.transcriptionDidUpdate()
    }

    @objc private func handleSegmentCommit(_ notification: Notification) {
        guard let controller = activeController else { return }
        controller.segmentDidCommit()
    }

    @objc private func handleDictationStopped(_ notification: Notification) {
        guard let controller = activeController else {
            // No active controller — ignore (text already committed or lost)
            return
        }
        controller.dictationDidStop()
    }

    @objc private func handleDictationCancelled(_ notification: Notification) {
        guard let controller = activeController else { return }
        controller.dictationDidCancel()
    }
}
```

### Dual-Mode Routing in StreamingInsertionService

```swift
enum InsertionBackend {
    case typingService    // AX/CGEvent (existing fallback)
    case inputMethod      // IMKit IPC (primary when available)
}
```

At session start, `StreamingInsertionService` checks if the FluidVoice IM is
the active input source (via `TISCopyCurrentKeyboardInputSource` +
`kTISPropertyInputSourceID` match). If yes, uses `.inputMethod` backend. If no,
falls back to `.typingService` (existing behavior).

When using `.inputMethod` backend:
- `handlePartialUpdate` writes to plist (atomic) + posts `transcriptionUpdated`
  with `deliverImmediately: true`
- `stop()` writes final text + posts `dictationStopped`
- `cancel()` posts `dictationCancelled`
- No AX APIs, no CGEvents, no TypingService calls
- No capability probing needed (marked text works everywhere)
- No interference detection needed (the IM handles app switching natively)

The `.inputMethod` backend still tracks `desiredText`/`appliedText`.
`appliedText` is set to the text sent via IPC (we trust the IM applied it,
since `setMarkedText` is reliable). On `stop()`, finalization uses the same
`stopAndProcessLiveDictation()` flow — the only difference is the final text
is committed via IPC (`dictationStopped` notification) instead of AX
`replaceAllInsertedText`. `committedPrefix` tracking is preserved for session
splits from `clientDeactivated`. Segment extraction on finalization uses the
same prefix-matching as the AX path. `replaceAllInsertedText(with:)` equivalent:
IM commits final text, which replaces the current marked text (natural IMKit
behavior — `insertText` replaces marked text).

---

## DRY Invariants

1. **Text insertion routing is decided once per session** — at `start()` time.
   No mid-session switching between backends.
2. **IPC state file is the single source of truth** for transcription data
   between main app and IM. No redundant channels.
3. **Marked text lifecycle is managed solely by FluidVoiceInputController** —
   the main app never calls setMarkedText/insertText directly.
4. **IM installation logic lives in one place** — `InputMethodInstaller`.
5. **The existing AX/CGEvent path is not modified** — it remains the fallback,
   untouched by this work.
6. **IPC constants are defined once in `FluidVoiceIMIPC`** — notification names,
   plist keys, paths, and bundle IDs are never duplicated as string literals.
   Both the main app and IM import the same shared file.

---

## Decision Log

| # | Decision | Rationale |
|---|----------|-----------|
| 1 | Always-active IM with transparent pass-through | Simpler than auto-switching input sources. No risk of `TISSelectInputSource` race conditions. User selects the IM once and forgets about it. |
| 2 | Shared plist + DistributedNotification for IPC | Simplest reliable IPC. ~1-5ms latency is fine for 5-10Hz transcription updates. No connection management, no reconnection logic. Plist survives IM restarts. |
| 3 | Auto-install on first launch, prompt to enable | Minimizes friction. The IM is bundled inside FluidVoice.app/Contents/Resources/ and copied to ~/Library/Input Methods/ automatically. User only needs to enable it in System Settings. |
| 4 | Dual-mode routing with fallback | Users who don't install the IM still get the AX/CGEvent path. No functionality regression. |
| 5 | `NSAttributedString` with `underlineStyle: .single` for marked text | Matches macOS built-in dictation appearance. Subtle underline, no background color. |
| 6 | `deactivateServer` commits pending transcription | Standard IMKit pattern. When user switches apps during dictation, the marked text commits as-is (same as session-split behavior). |
| 7 | `handle(_:client:)` returns `false` for all events when not dictating | Complete transparency. Zero impact on typing experience. |
| 8 | IM target is a separate Xcode target in the same project | Shares code (like the plist path constant) via a shared framework or file references. Simpler than a separate repo. |
| 9 | `com.fluidvoice.inputmethod` as IM bundle identifier | Distinct from main app (`com.fluidvoice.FluidVoice`). Required for TIS registration. |
| 10 | Plist timestamp field for staleness detection | IM ignores updates where plist timestamp is older than the last processed update. Prevents stale reads after notification coalescing. |
| 11 | No candidate window | This is a dictation IM, not a character-selection IM. No `IMKCandidates` window needed. |
| 12 | Escape key during dictation triggers cancel | When `isDictating`, intercept Escape in `handle(_:client:)`, post cancellation notification to main app, and call `setMarkedText("", selectionRange:, replacementRange:)` on the client. Return `true` to consume the event. |
| 13 | Secure input fields disable all streaming insertion (no fallback) | When `IsSecureEventInputEnabled()` returns true, the IM refuses to show marked text and the main app does NOT fall back to AX/CGEvent. Dictation is effectively paused — text buffers as `pendingText` (same as app-switch pause behavior). When the secure field loses focus, insertion resumes. This prevents any dictated text from being exposed in password fields. |
| 14 | No mid-session backend switching | If the IM becomes unavailable mid-session (crash, user disables it), the session degrades gracefully: committed text stays, pending marked text is lost. The session stops and the user must restart dictation. No automatic fallback to AX/CGEvent mid-session. |
| 15 | User typing during dictation triggers `commitComposition` | When the user types a character during active dictation, IMKit automatically calls `commitComposition`. The `commitComposition(_:)` override commits the current marked text and notifies the main app to split the session. The committed marked text becomes part of `committedPrefix`, and a new segment starts. |
| 16 | FluidVoice IM shows a custom icon in the input source menu bar | Accepted trade-off for the always-active model. The `tsInputMethodIconFileKey` in Info.plist points to a custom icon. Users see the FluidVoice icon in the menu bar input source switcher. |
| 17 | Active controller tracking via server-scoped coordinator | `IMCoordinator` singleton owns all IPC notification observers. Controllers register/unregister in `activateServer`/`deactivateServer`. This avoids duplicate observers from multiple controller instances and ensures notifications route to the correct (active) controller. Analytics uses `insertion_backend` property name to match existing convention. |

---

## Task Definitions

### Phase 1: IM Foundation

#### IM-01: Create FluidVoiceIM.app Target

**Estimated effort:** 2 hours
**Dependencies:** None
**Files:** New Xcode target, new directory `Sources/FluidVoiceIM/`

Create a new macOS app target in the Xcode project for the input method.

**Deliverables:**
- New target `FluidVoiceIM` in `Fluid.xcodeproj`
- `Sources/Shared/IMKIPCConstants.swift` — shared IPC constants (notification
  names, plist keys, paths). Added to BOTH main app and IM targets.
- `Sources/FluidVoiceIM/AppDelegate.swift` — `IMKServer` initialization,
  posts `imReady` notification on launch
- `Sources/FluidVoiceIM/IMCoordinator.swift` — singleton coordinator with
  notification observers (see Architecture Overview)
- `Sources/FluidVoiceIM/Info.plist` — all required IM keys including
  `tsInputMethodIconFileKey`
- `Sources/FluidVoiceIM/FluidVoiceInputController.swift` — minimal stub
  that returns `false` from `handle(_:client:)`, includes `recognizedEvents(_:)`
- Build the IM target successfully

**Info.plist required keys:**
```xml
InputMethodConnectionName: com.fluidvoice.inputmethod_Connection
InputMethodServerControllerClass: FluidVoiceInputController
LSBackgroundOnly: true
tsInputMethodCharacterRepertoireKey: [Latn]
TISIntendedLanguage: en
NSPrincipalClass: NSApplication
LSMultipleInstancesProhibited: true
CFBundleIdentifier: com.fluidvoice.inputmethod
tsInputMethodIconFileKey: FluidVoiceIM
```

**AppDelegate pattern:**
```swift
import Cocoa
import InputMethodKit

@main
class AppDelegate: NSObject, NSApplicationDelegate {
    var server: IMKServer!

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let name = Bundle.main.infoDictionary?["InputMethodConnectionName"] as? String else {
            NSLog("[FluidVoiceIM] FATAL: Missing InputMethodConnectionName")
            NSApp.terminate(nil)
            return
        }
        server = IMKServer(name: name, bundleIdentifier: Bundle.main.bundleIdentifier)
        NSLog("[FluidVoiceIM] IMKServer started: \(name)")

        // Initialize the coordinator (sets up notification observers)
        _ = IMCoordinator.shared

        // Notify main app that IM is ready
        DistributedNotificationCenter.default().postNotificationName(
            FluidVoiceIMIPC.imReady,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }
}
```

**Acceptance criteria:**
- Target builds as a .app bundle
- Info.plist contains all required keys including `tsInputMethodIconFileKey`
- IMKServer initializes without crash
- `imReady` notification posted from `applicationDidFinishLaunching`
- `IMCoordinator.shared` initialized on launch
- `handle(_:client:)` returns `false` for all events (transparent pass-through)
- `recognizedEvents(_:)` declares `.keyDown`

---

#### IM-02: FluidVoiceInputController with IPC

**Estimated effort:** 3 hours
**Dependencies:** IM-01
**Files:** `Sources/FluidVoiceIM/FluidVoiceInputController.swift`,
`Sources/FluidVoiceIM/IMCoordinator.swift` (already created in IM-01),
`Sources/Shared/IMKIPCConstants.swift` (created in IM-01)

Implement the full input controller that receives IPC from the coordinator and
drives marked text on the client. Includes critical edge cases: secure field
detection, nil client guards, `commitComposition`, and `inputControllerWillClose`.

**Shared constants** (used by both main app and IM):
```swift
// Sources/Shared/IMKIPCConstants.swift
import Foundation

enum FluidVoiceIMIPC {
    static let plistPath: String = {
        let appSupport = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/FluidVoice")
        // Ensure directory exists
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        return appSupport.appendingPathComponent("im-state.plist").path
    }()

    // Notifications: Main App → IM
    static let dictationStarted = Notification.Name("com.fluidvoice.im.dictationStarted")
    static let transcriptionUpdated = Notification.Name("com.fluidvoice.im.transcriptionUpdated")
    static let segmentCommit = Notification.Name("com.fluidvoice.im.segmentCommit")
    static let dictationStopped = Notification.Name("com.fluidvoice.im.dictationStopped")
    static let dictationCancelled = Notification.Name("com.fluidvoice.im.dictationCancelled")

    // Notifications: IM → Main App
    static let imReady = Notification.Name("com.fluidvoice.im.ready")
    static let clientDeactivated = Notification.Name("com.fluidvoice.im.clientDeactivated")
    static let cancelRequested = Notification.Name("com.fluidvoice.im.cancelRequested")
    static let secureFieldDetected = Notification.Name("com.fluidvoice.im.secureFieldDetected")
    static let secureFieldCleared = Notification.Name("com.fluidvoice.im.secureFieldCleared")

    // Plist keys
    static let keyPartialText = "partialText"
    static let keyCommitText = "commitText"
    static let keyFinalText = "finalText"
    static let keyIsDictating = "isDictating"
    static let keyTimestamp = "timestamp"

    // Input source ID for TIS lookup (more reliable than bundle ID for IM detection)
    static let imInputSourceID = "com.fluidvoice.inputmethod"
    static let imBundleID = "com.fluidvoice.inputmethod"
}
```

**FluidVoiceInputController implementation:**

```swift
import Carbon.HIToolbox
import InputMethodKit

@objc(FluidVoiceInputController)
class FluidVoiceInputController: IMKInputController {
    private(set) var isDictating = false
    private var currentMarkedText = ""
    private var lastProcessedTimestamp: TimeInterval = 0
    private var secureInputPaused = false

    // MARK: - Recognized events

    override func recognizedEvents(_ sender: Any!) -> Int {
        let events: NSEvent.EventTypeMask = [.keyDown]
        return Int(events.rawValue)
    }

    // MARK: - Keystroke handling

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event = event else { return false }

        // When not dictating, pass everything through
        if !isDictating { return false }

        // During dictation, intercept Escape to cancel
        if event.type == .keyDown && event.keyCode == UInt16(kVK_Escape) {
            let client = (sender as? IMKTextInput) ?? (self.client() as? IMKTextInput)
            cancelDictation(client: client)
            return true
        }

        // All other keys pass through during dictation too
        // (user can type alongside marked text — IMKit calls commitComposition automatically)
        return false
    }

    // MARK: - Commit composition

    override func commitComposition(_ sender: Any!) {
        if isDictating && !currentMarkedText.isEmpty {
            let client = (sender as? IMKTextInput) ?? (self.client() as? IMKTextInput)
            // Clear marked text first to sync IMKit internal state
            client?.setMarkedText(
                "",
                selectionRange: NSRange(location: 0, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
            )
            // Then commit the text
            client?.insertText(
                currentMarkedText,
                replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
            )
            currentMarkedText = ""
            // Notify main app — triggers session split
            DistributedNotificationCenter.default().postNotificationName(
                FluidVoiceIMIPC.clientDeactivated,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
        }
        // Do NOT call super — we've already committed. Calling super risks double-commit.
    }

    // MARK: - Server lifecycle

    override func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        IMCoordinator.shared.activeController = self
    }

    override func deactivateServer(_ sender: Any!) {
        // Commit pending marked text when user switches apps
        if isDictating && !currentMarkedText.isEmpty {
            let client = (sender as? IMKTextInput) ?? (self.client() as? IMKTextInput)
            client?.insertText(
                currentMarkedText,
                replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
            )
            currentMarkedText = ""
            // Notify main app of the app-switch
            DistributedNotificationCenter.default().postNotificationName(
                FluidVoiceIMIPC.clientDeactivated,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
        }
        if IMCoordinator.shared.activeController === self {
            IMCoordinator.shared.activeController = nil
        }
        super.deactivateServer(sender)
    }

    // MARK: - Controller will close

    override func inputControllerWillClose() {
        // Commit any remaining marked text before the controller is deallocated
        if isDictating && !currentMarkedText.isEmpty {
            if let client = self.client() as? IMKTextInput {
                client.insertText(
                    currentMarkedText,
                    replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
                )
            }
            currentMarkedText = ""
            DistributedNotificationCenter.default().postNotificationName(
                FluidVoiceIMIPC.clientDeactivated,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
        }
        if IMCoordinator.shared.activeController === self {
            IMCoordinator.shared.activeController = nil
        }
        super.inputControllerWillClose()
    }

    // MARK: - Coordinator callbacks

    func dictationDidStart() {
        isDictating = true
        currentMarkedText = ""
        lastProcessedTimestamp = 0
        secureInputPaused = false
    }

    func transcriptionDidUpdate() {
        guard isDictating else { return }

        // Check for secure input — pause display, notify main app
        if IsSecureEventInputEnabled() {
            if !secureInputPaused {
                secureInputPaused = true
                DistributedNotificationCenter.default().postNotificationName(
                    FluidVoiceIMIPC.secureFieldDetected,
                    object: nil,
                    userInfo: nil,
                    deliverImmediately: true
                )
            }
            return
        }
        // Resume from secure input pause
        if secureInputPaused {
            secureInputPaused = false
            DistributedNotificationCenter.default().postNotificationName(
                FluidVoiceIMIPC.secureFieldCleared,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
        }

        guard let client = self.client() as? IMKTextInput else {
            // No active client — notify main app
            DistributedNotificationCenter.default().postNotificationName(
                FluidVoiceIMIPC.clientDeactivated,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            return
        }

        guard let state = NSDictionary(contentsOfFile: FluidVoiceIMIPC.plistPath),
              let text = state[FluidVoiceIMIPC.keyPartialText] as? String,
              let timestamp = state[FluidVoiceIMIPC.keyTimestamp] as? TimeInterval,
              timestamp > lastProcessedTimestamp else {
            return
        }

        lastProcessedTimestamp = timestamp
        currentMarkedText = text
        client.setMarkedText(
            styledMarkedText(text),
            selectionRange: NSRange(location: text.utf16.count, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
        )
    }

    func segmentDidCommit() {
        guard isDictating else { return }
        guard let client = self.client() as? IMKTextInput else { return }
        guard let state = NSDictionary(contentsOfFile: FluidVoiceIMIPC.plistPath),
              let commitText = state[FluidVoiceIMIPC.keyCommitText] as? String,
              !commitText.isEmpty else {
            return
        }

        client.insertText(
            commitText,
            replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
        )

        // Set marked text for the uncommitted tail (next segment)
        if let partialText = state[FluidVoiceIMIPC.keyPartialText] as? String,
           !partialText.isEmpty {
            client.setMarkedText(
                styledMarkedText(partialText),
                selectionRange: NSRange(location: partialText.count, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
            )
            currentMarkedText = partialText
        } else {
            currentMarkedText = ""
        }
    }

    func dictationDidStop() {
        guard isDictating else { return }
        guard let client = self.client() as? IMKTextInput else {
            isDictating = false
            return
        }
        guard let state = NSDictionary(contentsOfFile: FluidVoiceIMIPC.plistPath),
              let finalText = state[FluidVoiceIMIPC.keyFinalText] as? String else {
            isDictating = false
            return
        }

        client.insertText(
            finalText,
            replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
        )
        currentMarkedText = ""
        isDictating = false
    }

    func dictationDidCancel() {
        guard isDictating else { return }
        if let client = self.client() as? IMKTextInput {
            client.setMarkedText(
                NSAttributedString(string: ""),
                selectionRange: NSRange(location: 0, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
            )
        }
        currentMarkedText = ""
        isDictating = false
    }

    // MARK: - Private helpers

    private func cancelDictation(client: IMKTextInput?) {
        client?.setMarkedText(
            NSAttributedString(string: ""),
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
        )
        currentMarkedText = ""
        isDictating = false
        // Post cancel REQUEST to main app (distinct from Main→IM dictationCancelled)
        DistributedNotificationCenter.default().postNotificationName(
            FluidVoiceIMIPC.cancelRequested,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    private func styledMarkedText(_ text: String) -> NSAttributedString {
        let attrs: [NSAttributedString.Key: Any] = [
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .underlineColor: NSColor.tertiaryLabelColor
        ]
        return NSAttributedString(string: text, attributes: attrs)
    }
}
```

**Acceptance criteria:**
- IM receives notifications via coordinator and updates marked text
- Transparent pass-through verified (typing works normally when not dictating)
- Escape cancels dictation during active session
- `deactivateServer` commits marked text with fallback client casting
- `commitComposition` commits marked text and notifies main app
- `inputControllerWillClose` cleans up properly
- `recognizedEvents` declares `.keyDown`
- Timestamp-based staleness check prevents stale updates
- Secure input fields are detected and dictation display is refused
- All `IMKTextInput` client calls are guarded against nil
- All notification postings use `deliverImmediately: true`
- Verify in Terminal.app: install IM, enable, start dictation, confirm marked
  text appears and commits correctly

---

### Phase 2: Main App Integration

#### IM-03: IPC Layer in StreamingInsertionService

**Estimated effort:** 2 hours
**Dependencies:** IM-02
**Files:** `Sources/Fluid/Services/StreamingInsertionService.swift`,
`Sources/Shared/IMKIPCConstants.swift` (created in IM-01)

Add the `.inputMethod` insertion backend to `StreamingInsertionService`.
Includes dual-mode detection (merged from former IM-06) and secure field
handling.

**Changes to StreamingInsertionService:**

1. Add `InsertionBackend` enum and `backend` property.
2. At session start, detect if IM is active via `TISCopyCurrentKeyboardInputSource`
   using `kTISPropertyInputSourceID` (more reliable than `kTISPropertyBundleID`
   for input methods with multiple sources).
3. Add `writeIMState(_:)` method that writes to the shared plist using
   `NSDictionary.write(toFile:atomically:true)`.
4. Add `postIMNotification(_:)` method for DistributedNotification with
   `deliverImmediately: true`.
5. In `handlePartialUpdate` / `handlePipelineTextUpdate`: if backend is
   `.inputMethod`, write partial text to plist + post notification instead
   of calling `executeInsertion`.
6. In `stop()`: write final text + post `dictationStopped`.
7. In `cancel()`: post `dictationCancelled`.
8. Observe `clientDeactivated` notification from IM → trigger `splitSession`.
9. Cache the detection result for the session duration (don't re-check mid-session).
10. Log the selected backend at session start.
11. Add analytics property `insertion_backend: "input_method" | "typing_service"`
    to `streamingDictationStarted` and `streamingDictationCompleted` events.

**IM active detection:**
```swift
private func isFluidVoiceIMActive() -> Bool {
    guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
        return false
    }
    guard let sourceIDPtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else {
        return false
    }
    let sourceID = Unmanaged<CFString>.fromOpaque(sourceIDPtr)
        .takeUnretainedValue() as String
    return sourceID == FluidVoiceIMIPC.imInputSourceID
}
```

**Plist writing (atomic):**
```swift
private func writeIMState(_ dict: [String: Any]) {
    let nsDict = dict as NSDictionary
    nsDict.write(toFile: FluidVoiceIMIPC.plistPath, atomically: true)
}
```

**Notification posting:**
```swift
private func postIMNotification(_ name: Notification.Name) {
    DistributedNotificationCenter.default().postNotificationName(
        name,
        object: nil,
        userInfo: nil,
        deliverImmediately: true
    )
}
```

**Segment/finalization semantics:** The `.inputMethod` backend still tracks
`desiredText`/`appliedText`. `appliedText` is set to the text sent via IPC
(we trust the IM applied it, since `setMarkedText` is reliable). On `stop()`,
finalization uses the same `stopAndProcessLiveDictation()` flow — the only
difference is the final text is committed via IPC (`dictationStopped`
notification) instead of AX `replaceAllInsertedText`. `committedPrefix`
tracking is preserved for session splits from `clientDeactivated`. Segment
extraction on finalization uses the same prefix-matching as the AX path.

**Secure field handling:** When `IsSecureEventInputEnabled()` returns true at
session start, the `.inputMethod` backend pauses insertion — text buffers as
`pendingText` (same as app-switch pause behavior). When the secure field loses
focus, insertion resumes. No fallback to AX/CGEvent.

**Key design point:** When using `.inputMethod` backend:
- No `Task.detached` for AX work (no AX work needed)
- No capability probing
- No interference detection (IM handles app switching via `deactivateServer`)
- No backspace/retype
- No clipboard
- The state machine still applies (idle→preparing→streaming→finalizing→idle)
- `desiredText` / `appliedText` still tracked (for segment extraction)
- Session splitting triggered by `clientDeactivated` notification from IM

**Acceptance criteria:**
- `.inputMethod` backend selected when IM is active (using `kTISPropertyInputSourceID`)
- Plist written atomically on each partial update
- All notifications posted with `deliverImmediately: true`
- Fallback to `.typingService` when IM not active
- Session splitting on `clientDeactivated`
- Backend logged and tracked in analytics (`insertion_backend` property)
- Secure field pauses insertion (no fallback)
- `committedPrefix` and segment extraction work correctly with IM backend

---

#### IM-04: Auto-Install and Update Logic

**Estimated effort:** 2 hours
**Dependencies:** IM-01
**Files:** New `Sources/Fluid/Services/InputMethodInstaller.swift`

Create a service that manages the IM installation lifecycle.

**InputMethodInstaller responsibilities:**
1. Check if `FluidVoiceIM.app` exists in `~/Library/Input Methods/`
2. Compare bundle version with bundled copy in `FluidVoice.app/Contents/Resources/`
3. If missing or outdated: kill existing IM process, copy new version, register
4. Provide `isIMInstalled` and `isIMEnabled` computed properties

**Key methods:**
```swift
class InputMethodInstaller {
    static let shared = InputMethodInstaller()

    private let imDestinationDir: String = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Input Methods").path
    }()
    private let imAppName = "FluidVoiceIM.app"
    private var imDestinationPath: String { "\(imDestinationDir)/\(imAppName)" }

    var isIMInstalled: Bool { FileManager.default.fileExists(atPath: imDestinationPath) }

    var isIMEnabled: Bool {
        // Check TISCreateInputSourceList for our input source ID with isEnabled == true
    }

    func installOrUpdate() throws {
        // 1. Find bundled IM in app resources
        // 2. Create ~/Library/Input Methods/ if needed
        // 3. Kill running IM process (by bundle ID)
        // 4. Remove old version
        // 5. Copy new version
        // 6. TISRegisterInputSource
    }

    func openInputSourceSettings() {
        // Open System Settings > Keyboard > Input Sources
        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}
```

**Call site:** In `AppDelegate` or `ContentView` `onAppear`:
```swift
// Auto-install on launch (silent, no UI)
try? InputMethodInstaller.shared.installOrUpdate()

// If IM installed but not enabled, show onboarding prompt (IM-05)
if InputMethodInstaller.shared.isIMInstalled && !InputMethodInstaller.shared.isIMEnabled {
    // show prompt
}
```

**Acceptance criteria:**
- IM auto-installed on first launch
- Old versions replaced on update
- `TISRegisterInputSource` called after install
- Running IM process killed before replacement
- `isIMInstalled` and `isIMEnabled` return correct values
- Uses `FileManager.default.homeDirectoryForCurrentUser` (not `NSString.expandingTildeInPath`)

---

#### IM-05: Onboarding UI Prompt

**Estimated effort:** 1 hour
**Dependencies:** IM-04
**Files:** `Sources/Fluid/UI/SettingsView.swift`, possibly new
`Sources/Fluid/UI/InputMethodOnboardingView.swift`

Add a prompt that guides users to enable the FluidVoice input method.

**Where it appears:**
1. Below the Dictation Style picker in Preferences, when the IM is installed
   but not enabled. Inline note: "Enable the FluidVoice Input Method for the
   best live dictation experience in all apps including terminals."
   Button: "Open Keyboard Settings"
2. As a one-time sheet on first launch after IM installation, if a live
   dictation style is selected.

**Do NOT auto-enable the IM** — macOS requires user action in System Settings.
The app can only register (make it available) and guide the user.

**Acceptance criteria:**
- Inline note visible when IM installed but not enabled
- "Open Keyboard Settings" button opens the correct System Settings pane
- Note disappears once IM is enabled (check on `NSApplication.didBecomeActiveNotification`)
- No prompt if IM is already enabled
- No prompt if dictation style is `.classic`

---

### Phase 3: Edge Cases and Polish

#### IM-06: Edge Case Handling

**Estimated effort:** 2 hours
**Dependencies:** IM-02, IM-03
**Files:** `Sources/FluidVoiceIM/FluidVoiceInputController.swift`,
`Sources/FluidVoiceIM/IMCoordinator.swift`,
`Sources/Fluid/Services/StreamingInsertionService.swift`

Handle remaining edge cases not covered by IM-02 and IM-03.

**Edge case 1: Rapid notifications coalesce.**
- `DistributedNotificationCenter` may coalesce notifications.
- The IM should always read the plist on any notification, using the timestamp
  to skip stale reads. Even if 3 `transcriptionUpdated` notifications coalesce
  into 1, the IM reads the latest plist state.
- Mitigated by `deliverImmediately: true` on all postings, but the timestamp
  check remains as a safety net.

**Edge case 2: Main app crashes during dictation.**
- The coordinator should have a watchdog: if no notification arrives within
  30 seconds during `isDictating`, auto-commit the current marked text and reset.
- Read the plist timestamp; if it's stale, commit and reset.

**Edge case 3: IM crashes during dictation.**
- The main app detects the IM is gone. The session **stops and the user must
  restart dictation** (Decision #14). Committed text stays, pending marked
  text is lost. No mid-session backend switching.
- The `StreamingInsertionService` can listen for
  `NSWorkspace.didTerminateApplicationNotification` with the IM bundle ID.

**Edge case 4: User disables IM in System Settings during dictation.**
- macOS will call `deactivateServer` on the IM, which commits marked text.
- Main app detects the backend is gone on next update — session stops per
  Decision #14.

**Acceptance criteria:**
- Stale plist reads are skipped
- Watchdog commits after 30s silence
- IM crash stops the session gracefully (no mid-session fallback)
- Verify in Terminal.app: start dictation, force-quit IM, confirm session
  stops and committed text is preserved

---

#### IM-07: Integration Tests

**Estimated effort:** 1 hour
**Dependencies:** All IM tasks
**Files:** `Tests/FluidDictationIntegrationTests/IMKitIntegrationTests.swift`

**Tests:**
1. `testIMIPCConstantsAreConsistent` — plist path, notification names, keys
2. `testPlistWriteAndRead` — write state atomically, read back, verify round-trip
3. `testTimestampStalenessDetection` — verify newer timestamps are accepted,
   older are rejected
4. `testInsertionBackendDetection` — mock TIS functions to verify detection logic
   using `kTISPropertyInputSourceID`
5. `testIMInstallerPathComputation` — verify installation paths are correct,
   uses `FileManager.default.homeDirectoryForCurrentUser`
6. `testDualModeRouting` — verify `.inputMethod` backend skips AX/CGEvent calls
7. `testFallbackOnIMUnavailable` — verify fallback to `.typingService`
8. `testSecureFieldPausesInsertion` — verify secure input pauses, not falls back
9. `testCommitCompositionSplitsSession` — verify user typing triggers session split
10. `testCoordinatorRoutesToActiveController` — verify coordinator routes to
    correct controller and ignores when none active

**Acceptance criteria:**
- All tests pass
- IPC protocol round-trip verified
- Detection logic verified with mocks
- Verify in Terminal.app: full end-to-end dictation session with marked text,
  commit, cancel, and app-switch

---

## Execution Order

```
Phase 1: IM Foundation
  IM-01: Create FluidVoiceIM.app target (+ IMCoordinator, Info.plist with icon key)
  IM-02: FluidVoiceInputController with IPC (+ commitComposition, recognizedEvents,
         inputControllerWillClose, secure field detection, nil client guards)

Phase 2: Main App Integration
  IM-03: IPC layer in StreamingInsertionService (+ dual-mode detection,
         atomic plist writes, segment/finalization semantics, secure field policy,
         analytics with insertion_backend property)
  IM-04: Auto-install/update logic
  IM-05: Onboarding UI prompt

Phase 3: Edge Cases and Polish
  IM-06: Edge case handling (notification coalescing, watchdog, IM crash → stop session)
  IM-07: Integration tests
```

---

## Review Criteria (for all tasks)

- IMKit API usage follows established patterns (Gureum, XKey, macOS_IMKitSample_2021)
- `handle(_:client:)` returns `false` for transparent pass-through
- `recognizedEvents(_:)` declares `.keyDown`
- `commitComposition(_:)` commits marked text and notifies main app
- All `IMKTextInput` client calls are guarded against nil
- Client casting uses fallback pattern: `(sender as? IMKTextInput) ?? (self.client() as? IMKTextInput)`
- `deactivateServer` commits pending marked text
- `inputControllerWillClose` cleans up and deregisters from coordinator
- IPC plist writes use `NSDictionary.write(toFile:atomically:true)`
- Plist path is `~/Library/Application Support/FluidVoice/im-state.plist`
- All notification postings use `deliverImmediately: true`
- Timestamp staleness check prevents stale reads
- Secure input fields disable all insertion (no fallback to AX/CGEvent)
- No mid-session backend switching
- `imReady` posted from `AppDelegate.applicationDidFinishLaunching`
- IPC observers live in `IMCoordinator` singleton, not in individual controllers
- TIS detection uses `kTISPropertyInputSourceID`
- Uses `kVK_Escape` from `Carbon.HIToolbox` (not `0x35`)
- Uses `FileManager.default.homeDirectoryForCurrentUser` (not `NSString.expandingTildeInPath`)
- No DispatchQueue.sync from MainActor
- No force unwraps on IMKit `Any!` parameters
- Shared constants from `FluidVoiceIMIPC` used consistently (no string literals)
- Main app never imports InputMethodKit (only the IM target does)
- IM target never imports FluidVoice app code (only shared constants)
- Analytics uses `insertion_backend` property name (matches existing convention)
