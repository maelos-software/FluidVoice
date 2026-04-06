import Foundation
import XCTest

@testable import FluidVoice_Debug

@MainActor
final class IMKitIntegrationTests: XCTestCase {

    // MARK: - IPC Constants Consistency

    func testIPCConstantsAreConsistent() {
        // All notification name strings should contain "com.fluidvoice.im"
        let notificationNames: [Notification.Name] = [
            FluidVoiceIMIPC.dictationStarted,
            FluidVoiceIMIPC.transcriptionUpdated,
            FluidVoiceIMIPC.segmentCommit,
            FluidVoiceIMIPC.dictationStopped,
            FluidVoiceIMIPC.dictationCancelled,
            FluidVoiceIMIPC.imReady,
            FluidVoiceIMIPC.clientDeactivated,
            FluidVoiceIMIPC.cancelRequested,
            FluidVoiceIMIPC.secureFieldDetected,
            FluidVoiceIMIPC.secureFieldCleared,
        ]

        for name in notificationNames {
            XCTAssertTrue(
                name.rawValue.contains("com.fluidvoice.im"),
                "Notification name '\(name.rawValue)' should contain 'com.fluidvoice.im'"
            )
        }

        // Plist path should contain "im-state.plist"
        XCTAssertTrue(
            FluidVoiceIMIPC.plistPath.contains("im-state.plist"),
            "plistPath '\(FluidVoiceIMIPC.plistPath)' should contain 'im-state.plist'"
        )

        // All key strings should be non-empty
        let keys = [
            FluidVoiceIMIPC.keyPartialText,
            FluidVoiceIMIPC.keyCommitText,
            FluidVoiceIMIPC.keyFinalText,
            FluidVoiceIMIPC.keyIsDictating,
            FluidVoiceIMIPC.keyTimestamp,
        ]

        for key in keys {
            XCTAssertFalse(key.isEmpty, "IPC key should be non-empty")
        }
    }

    // MARK: - Plist Write and Read

    func testPlistWriteAndRead() {
        let plistPath = FluidVoiceIMIPC.plistPath

        // Clean up before test in case a previous run left a file
        let fm = FileManager.default
        if fm.fileExists(atPath: plistPath) {
            try? fm.removeItem(atPath: plistPath)
        }

        defer {
            // Clean up after test
            try? fm.removeItem(atPath: plistPath)
        }

        let timestamp = Date().timeIntervalSinceReferenceDate
        let stateDict: NSDictionary = [
            FluidVoiceIMIPC.keyPartialText: "Hello world",
            FluidVoiceIMIPC.keyIsDictating: true,
            FluidVoiceIMIPC.keyTimestamp: timestamp,
        ]

        // Write
        let writeSuccess = stateDict.write(toFile: plistPath, atomically: true)
        XCTAssertTrue(writeSuccess, "NSDictionary.write(toFile:atomically:) should succeed")

        // Read back
        guard let readDict = NSDictionary(contentsOfFile: plistPath) else {
            XCTFail("Failed to read plist back from \(plistPath)")
            return
        }

        // Verify round-trip
        XCTAssertEqual(
            readDict[FluidVoiceIMIPC.keyPartialText] as? String,
            "Hello world",
            "partialText should round-trip correctly"
        )
        XCTAssertEqual(
            readDict[FluidVoiceIMIPC.keyIsDictating] as? Bool,
            true,
            "isDictating should round-trip correctly"
        )
        let readTimestamp = readDict[FluidVoiceIMIPC.keyTimestamp] as? Double
        XCTAssertNotNil(readTimestamp, "timestamp should be present in plist")
        if let readTimestamp {
            XCTAssertEqual(
                readTimestamp,
                timestamp,
                accuracy: 0.001,
                "timestamp should round-trip correctly"
            )
        }
    }

    // MARK: - Timestamp Staleness Detection

    func testTimestampStalenessDetection() {
        let plistPath = FluidVoiceIMIPC.plistPath

        defer {
            try? FileManager.default.removeItem(atPath: plistPath)
        }

        let baseTimestamp = Date().timeIntervalSinceReferenceDate

        // Write first state with timestamp T
        let state1: NSDictionary = [
            FluidVoiceIMIPC.keyPartialText: "First",
            FluidVoiceIMIPC.keyTimestamp: baseTimestamp,
        ]
        XCTAssertTrue(state1.write(toFile: plistPath, atomically: true), "First write should succeed")

        // Write second state with timestamp T+1 (newer)
        let state2: NSDictionary = [
            FluidVoiceIMIPC.keyPartialText: "Second",
            FluidVoiceIMIPC.keyTimestamp: baseTimestamp + 1.0,
        ]
        XCTAssertTrue(state2.write(toFile: plistPath, atomically: true), "Second write should succeed")

        // Verify the second write has a newer timestamp
        guard let readAfterSecond = NSDictionary(contentsOfFile: plistPath) else {
            XCTFail("Failed to read plist after second write")
            return
        }
        let secondTimestamp = readAfterSecond[FluidVoiceIMIPC.keyTimestamp] as? Double ?? 0
        XCTAssertGreaterThan(
            secondTimestamp,
            baseTimestamp,
            "Second write should have a newer timestamp than the base"
        )

        // Write with timestamp T-1 (older / stale)
        let state3: NSDictionary = [
            FluidVoiceIMIPC.keyPartialText: "Stale",
            FluidVoiceIMIPC.keyTimestamp: baseTimestamp - 1.0,
        ]
        XCTAssertTrue(state3.write(toFile: plistPath, atomically: true), "Third write should succeed")

        // Reading the plist now shows the oldest timestamp (simulating stale data on disk)
        guard let readAfterStale = NSDictionary(contentsOfFile: plistPath) else {
            XCTFail("Failed to read plist after stale write")
            return
        }
        let staleTimestamp = readAfterStale[FluidVoiceIMIPC.keyTimestamp] as? Double ?? 0
        XCTAssertLessThan(
            staleTimestamp,
            baseTimestamp,
            "Stale write should show an older timestamp than the base"
        )
        XCTAssertEqual(
            readAfterStale[FluidVoiceIMIPC.keyPartialText] as? String,
            "Stale",
            "Plist should contain the stale data (no built-in staleness guard at the file level)"
        )
    }

    // MARK: - Installer Path Computation

    func testInstallerPathComputation() {
        let path = InputMethodInstaller.shared.imDestinationPath
        XCTAssertTrue(
            path.hasSuffix("Library/Input Methods/FluidVoiceIM.app"),
            "imDestinationPath '\(path)' should end with 'Library/Input Methods/FluidVoiceIM.app'"
        )
    }

    // MARK: - Installer Status When Not Installed

    func testInstallerStatusWhenNotInstalled() {
        let installer = InputMethodInstaller.shared
        let destinationPath = installer.imDestinationPath

        // Only assert isIMInstalled == false if the app is genuinely not at the destination path.
        // This avoids false failures on machines where FluidVoiceIM is actually installed.
        if !FileManager.default.fileExists(atPath: destinationPath) {
            XCTAssertFalse(
                installer.isIMInstalled,
                "isIMInstalled should return false when FluidVoiceIM.app is not at '\(destinationPath)'"
            )
        } else {
            // IM is installed on this machine — verify isIMInstalled is consistent
            XCTAssertTrue(
                installer.isIMInstalled,
                "isIMInstalled should return true when FluidVoiceIM.app exists at '\(destinationPath)'"
            )
        }
    }

    // MARK: - InsertionBackend Enum

    func testInsertionBackendEnum() {
        // Verify both cases exist and are distinct
        let typingServiceBackend = StreamingInsertionService.InsertionBackend.typingService
        let inputMethodBackend = StreamingInsertionService.InsertionBackend.inputMethod

        // Use Mirror to confirm the enum case names
        let typingServiceLabel = String(describing: typingServiceBackend)
        let inputMethodLabel = String(describing: inputMethodBackend)

        XCTAssertEqual(typingServiceLabel, "typingService", "Expected .typingService case")
        XCTAssertEqual(inputMethodLabel, "inputMethod", "Expected .inputMethod case")
        XCTAssertNotEqual(
            typingServiceLabel,
            inputMethodLabel,
            "InsertionBackend cases should be distinct"
        )
    }

    // MARK: - IPC Notification Names Are Distinct

    func testIPCNotificationNamesAreDistinct() {
        let allNames: [Notification.Name] = [
            FluidVoiceIMIPC.dictationStarted,
            FluidVoiceIMIPC.transcriptionUpdated,
            FluidVoiceIMIPC.segmentCommit,
            FluidVoiceIMIPC.dictationStopped,
            FluidVoiceIMIPC.dictationCancelled,
            FluidVoiceIMIPC.imReady,
            FluidVoiceIMIPC.clientDeactivated,
            FluidVoiceIMIPC.cancelRequested,
            FluidVoiceIMIPC.secureFieldDetected,
            FluidVoiceIMIPC.secureFieldCleared,
        ]

        // All 10 notification names should be present
        XCTAssertEqual(allNames.count, 10, "Expected exactly 10 IPC notification names")

        // All raw values should be unique
        let rawValues = allNames.map(\.rawValue)
        let uniqueRawValues = Set(rawValues)
        XCTAssertEqual(
            uniqueRawValues.count,
            rawValues.count,
            "All IPC notification names should be unique, but found duplicates: \(rawValues.filter { name in rawValues.filter { $0 == name }.count > 1 })"
        )
    }
}
