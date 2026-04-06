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
        guard let sources = TISCreateInputSourceList(nil, true)?.takeRetainedValue() as? [TISInputSource] else {
            return false
        }
        for source in sources {
            guard let sourceIDPtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { continue }
            let sourceID = Unmanaged<CFString>.fromOpaque(sourceIDPtr).takeUnretainedValue() as String
            if sourceID == FluidVoiceIMIPC.imInputSourceID {
                // Check if enabled
                guard let enabledPtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsEnabled) else { continue }
                let enabled = Unmanaged<CFBoolean>.fromOpaque(enabledPtr).takeUnretainedValue()
                return CFBooleanGetValue(enabled)
            }
        }
        return false
    }

    var isIMActive: Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return false }
        guard let sourceIDPtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return false }
        let sourceID = Unmanaged<CFString>.fromOpaque(sourceIDPtr).takeUnretainedValue() as String
        return sourceID == FluidVoiceIMIPC.imInputSourceID
    }

    // MARK: - Installation

    /// Installs or updates FluidVoiceIM.app from the app bundle to ~/Library/Input Methods/.
    /// Returns true on success.
    /// Installs or updates FluidVoiceIM.app from the app bundle to ~/Library/Input Methods/.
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
        // Wait for process to terminate (check with retry, not blocking sleep)
        for _ in 0..<10 {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: FluidVoiceIMIPC.imBundleID)
            if running.allSatisfy({ $0.isTerminated }) { break }
            Thread.sleep(forTimeInterval: 0.1) // Background thread, safe to sleep
        }
        // Force-terminate if still running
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

        // Register with macOS
        let url = URL(fileURLWithPath: imDestinationPath) as CFURL
        let status = TISRegisterInputSource(url)
        if status != noErr {
            DebugLogger.shared.warning("TISRegisterInputSource failed with status \(status)", source: "InputMethodInstaller")
            // Installation succeeded but registration failed — IM is on disk but macOS doesn't know about it
            return false
        }

        DebugLogger.shared.info("FluidVoiceIM installed/updated at \(imDestinationPath)", source: "InputMethodInstaller")
        return true
    }

    /// Opens System Settings to the Keyboard Input Sources pane.
    func openInputSourceSettings() {
        // macOS 13+ (Ventura and later)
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
}
