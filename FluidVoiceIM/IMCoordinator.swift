import Cocoa
import InputMethodKit

/// Server-scoped singleton that manages IPC with the FluidVoice main app.
/// Notification observers live here (not in per-client controllers) to avoid
/// fan-out when multiple controllers exist.
final class IMCoordinator {
    static let shared = IMCoordinator()

    /// The currently active input controller. Set by activateServer/deactivateServer.
    weak var activeController: FluidVoiceInputController?

    private init() {
        let dnc = DistributedNotificationCenter.default()

        dnc.addObserver(
            self,
            selector: #selector(handleDictationStarted),
            name: FluidVoiceIMIPC.dictationStarted,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        dnc.addObserver(
            self,
            selector: #selector(handleTranscriptionUpdated),
            name: FluidVoiceIMIPC.transcriptionUpdated,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        dnc.addObserver(
            self,
            selector: #selector(handleSegmentCommit),
            name: FluidVoiceIMIPC.segmentCommit,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        dnc.addObserver(
            self,
            selector: #selector(handleDictationStopped),
            name: FluidVoiceIMIPC.dictationStopped,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        dnc.addObserver(
            self,
            selector: #selector(handleDictationCancelled),
            name: FluidVoiceIMIPC.dictationCancelled,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )

        NSLog("[FluidVoiceIM] IMCoordinator initialized with notification observers")
    }

    // Note: deinit is omitted because this is a static singleton — it will never be deallocated.
    // Notification observers are effectively permanent for the lifetime of the process.

    // MARK: - Notification handlers — route to active controller

    @objc private func handleDictationStarted(_ notification: Notification) {
        DispatchQueue.main.async {
            guard let controller = self.activeController else {
                NSLog("[FluidVoiceIM] dictationStarted but no active controller")
                return
            }
            controller.dictationDidStart()
        }
    }

    @objc private func handleTranscriptionUpdated(_ notification: Notification) {
        DispatchQueue.main.async {
            guard let controller = self.activeController else { return }
            controller.transcriptionDidUpdate()
        }
    }

    @objc private func handleSegmentCommit(_ notification: Notification) {
        DispatchQueue.main.async {
            guard let controller = self.activeController else { return }
            controller.segmentDidCommit()
        }
    }

    @objc private func handleDictationStopped(_ notification: Notification) {
        DispatchQueue.main.async {
            guard let controller = self.activeController else { return }
            controller.dictationDidStop()
        }
    }

    @objc private func handleDictationCancelled(_ notification: Notification) {
        DispatchQueue.main.async {
            guard let controller = self.activeController else { return }
            controller.dictationDidCancel()
        }
    }
}
