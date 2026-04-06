import AppKit
import Carbon.HIToolbox

final class InputMethodInstaller {
    static let shared = InputMethodInstaller()

    private let imAppName = "FluidVoiceIM.app"
    private let imDestinationDir: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/Library/Input Methods"
    }()

    var imDestinationPath: String { "\(imDestinationDir)/\(imAppName)" }

    // MARK: - Status checks

    var isIMInstalled: Bool {
        FileManager.default.fileExists(atPath: imDestinationPath)
    }

    var isIMEnabled: Bool {
        return findInputSource(for: FluidVoiceIMIPC.imInputSourceModeID, enabledOnly: false) != nil
    }

    var isIMActive: Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return false }
        guard let sourceIDPtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return false }
        let sourceID = Unmanaged<CFString>.fromOpaque(sourceIDPtr).takeUnretainedValue() as String
        return sourceID == FluidVoiceIMIPC.imInputSourceModeID
    }

    // MARK: - Installation

    /// Runs entirely on a background queue to avoid blocking the main thread.
    func installOrUpdateAsync() {
        DispatchQueue.global(qos: .utility).async { [self] in
            self.installOrUpdateSync()
        }
    }

    /// Synchronous install — must be called from a background thread.
    @discardableResult
    private func installOrUpdateSync() -> Bool {
        guard let bundledIMPath = Bundle.main.path(forResource: "FluidVoiceIM", ofType: "app") else {
            DebugLogger.shared.warning("FluidVoiceIM.app not found in app bundle Resources", source: "InputMethodInstaller")
            return false
        }

        let fm = FileManager.default

        // Create destination directory if needed
        do {
            try fm.createDirectory(atPath: imDestinationDir, withIntermediateDirectories: true, attributes: nil)
        } catch {
            DebugLogger.shared.warning("Failed to create Input Methods directory: \(error)", source: "InputMethodInstaller")
            return false
        }

        // Kill existing IM process before replacing
        killIMProcess()
        for _ in 0..<10 {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: FluidVoiceIMIPC.imBundleID)
            if running.allSatisfy({ $0.isTerminated }) { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: FluidVoiceIMIPC.imBundleID) {
            if !app.isTerminated { app.forceTerminate() }
        }
        Thread.sleep(forTimeInterval: 0.1)

        // Remove old version if present
        if fm.fileExists(atPath: imDestinationPath) {
            do {
                try fm.removeItem(atPath: imDestinationPath)
            } catch {
                DebugLogger.shared.warning("Failed to remove old FluidVoiceIM: \(error)", source: "InputMethodInstaller")
                return false
            }
        }

        // Copy new version
        do {
            try fm.copyItem(atPath: bundledIMPath, toPath: imDestinationPath)
        } catch {
            DebugLogger.shared.warning("Failed to copy FluidVoiceIM: \(error)", source: "InputMethodInstaller")
            return false
        }

        // Step 1: Register with macOS
        let url = URL(fileURLWithPath: imDestinationPath) as CFURL
        let regStatus = TISRegisterInputSource(url)
        if regStatus != noErr {
            DebugLogger.shared.warning("TISRegisterInputSource failed with status \(regStatus)", source: "InputMethodInstaller")
            return false
        }
        DebugLogger.shared.info("TISRegisterInputSource succeeded", source: "InputMethodInstaller")

        // Step 2: Enable the input source (required on macOS 12+ per McBopomofo research)
        // Query TIS to find the newly registered mode, then enable it
        if let source = findInputSource(for: FluidVoiceIMIPC.imInputSourceModeID, enabledOnly: false) {
            let enableStatus = TISEnableInputSource(source)
            if enableStatus != noErr {
                DebugLogger.shared.warning("TISEnableInputSource failed with status \(enableStatus)", source: "InputMethodInstaller")
            } else {
                DebugLogger.shared.info("TISEnableInputSource succeeded for \(FluidVoiceIMIPC.imInputSourceModeID)", source: "InputMethodInstaller")
            }
        } else {
            // Mode not yet visible — may need logout/login for macOS to discover it
            DebugLogger.shared.warning("Could not find input source mode after registration — may need logout/login", source: "InputMethodInstaller")
        }

        DebugLogger.shared.info("FluidVoiceIM installed/updated at \(imDestinationPath)", source: "InputMethodInstaller")
        return true
    }

    /// Opens System Settings to the Keyboard Input Sources pane.
    func openInputSourceSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Private

    private func killIMProcess() {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: FluidVoiceIMIPC.imBundleID)
        for app in apps {
            app.terminate()
        }
    }

    /// Find a TISInputSource by its source ID. Searches all sources (including disabled).
    private func findInputSource(for sourceID: String, enabledOnly: Bool) -> TISInputSource? {
        guard let sources = TISCreateInputSourceList(nil, !enabledOnly)?.takeRetainedValue() as? [TISInputSource] else {
            return nil
        }
        for source in sources {
            guard let idPtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { continue }
            let id = Unmanaged<CFString>.fromOpaque(idPtr).takeUnretainedValue() as String
            if id == sourceID {
                return source
            }
        }
        return nil
    }
}
