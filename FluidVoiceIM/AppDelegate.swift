import Cocoa
import InputMethodKit

@main
class AppDelegate: NSObject, NSApplicationDelegate {
    var server: IMKServer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let name = Bundle.main.infoDictionary?["InputMethodConnectionName"] as? String else {
            NSLog("[FluidVoiceIM] FATAL: Missing InputMethodConnectionName in Info.plist")
            NSApp.terminate(nil)
            return
        }
        guard let s = IMKServer(name: name, bundleIdentifier: Bundle.main.bundleIdentifier) else {
            NSLog("[FluidVoiceIM] FATAL: IMKServer init returned nil for name: \(name)")
            NSApp.terminate(nil)
            return
        }
        server = s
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
        NSLog("[FluidVoiceIM] Posted imReady notification")
    }
}
