import XCTest
@testable import Umami

final class ConsentTests: XCTestCase {
    private let defaults = UserDefaults(suiteName: "umami.consent.\(UUID())")!
    private let uploader = RecordingUploader()
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func launch(enabled: Bool?, memoryOnly: Bool = false) -> UmamiClient {
        let config = Configuration(websiteId: "w", host: "app", baseURL: URL(string: "https://x.test")!,
                                   flushInterval: 3600, maxQueueSize: 10, batchSize: 10)
        let client = UmamiClient(config: config, deviceInfo: .current(), visitorId: VisitorID(),
                                 queue: EventQueue(fileURL: memoryOnly ? nil : file, maxSize: 10),
                                 uploader: uploader, defaults: defaults)
        client.start(enabledAtLaunch: enabled)
        client.drainForTesting()
        return client
    }

    func testRefusalBeforeLaunchAndLaterGrant() {
        let client = launch(enabled: false)
        client.track("before")
        client.recordLaunch()
        client.flush()
        client.drainForTesting()
        XCTAssertFalse(client.isEnabled)
        XCTAssertTrue(uploader.captured.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        client.setEnabled(true)
        client.track("after")
        client.flush()
        client.drainForTesting()
        XCTAssertEqual(uploader.captured.flatMap { $0 }.map { $0.payload.name }, ["after"])
        client.drainForTesting()
    }

    func testLaunchDecisionOverridesPreviousGrantAndRefusalPersists() {
        EnabledFlag.set(true, defaults)
        XCTAssertFalse(launch(enabled: false).isEnabled)
        XCTAssertFalse(launch(enabled: nil).isEnabled)
        let client = launch(enabled: true)
        client.flush()
        client.drainForTesting()
        XCTAssertEqual(uploader.captured.flatMap { $0 }.map { $0.payload.name }, [nil, "app_started"])
        client.drainForTesting()
    }

    func testMemoryQueueDoesNotRestoreOrPersistOfflineEvents() {
        uploader.result = false
        let first = launch(enabled: true, memoryOnly: true)
        first.track("offline")
        first.flush()
        first.drainForTesting()
        first.drainForTesting()
        XCTAssertEqual(uploader.captured.first?.count, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let second = launch(enabled: nil, memoryOnly: true)
        second.flush()
        second.drainForTesting()
        XCTAssertEqual(uploader.captured.last?.count, 2)
        second.drainForTesting()
    }

    func testMemoryOnlyDiscardsOldFilesBeforeReturningToDisk() throws {
        let marker = file.appendingPathExtension("marker")
        try Data("old".utf8).write(to: file)
        try Data("old".utf8).write(to: marker)
        XCTAssertFalse(Umami.prepareStorage(memoryOnly: true, queue: file, marker: marker, defaults: defaults))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertTrue(Umami.prepareStorage(memoryOnly: false, queue: file, marker: marker, defaults: defaults))
    }

    func testInaccessibleOldFileBlocksDiskReuse() throws {
        let marker = file.appendingPathExtension("marker")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertFalse(Umami.prepareStorage(memoryOnly: true, queue: file, marker: marker, defaults: defaults))
        XCTAssertFalse(Umami.prepareStorage(memoryOnly: false, queue: file, marker: marker, defaults: defaults))
        try FileManager.default.removeItem(at: file)
        XCTAssertTrue(Umami.prepareStorage(memoryOnly: false, queue: file, marker: marker, defaults: defaults))
    }

    func testCrashDuringPauseLeavesNoMarker() {
        let marker = file.appendingPathExtension("marker")
        CrashWatcher.prepare(markerURL: marker, device: .current(), image: nil)
        let previous = CrashWatcher.paused
        defer { CrashWatcher.paused = previous }
        CrashWatcher.paused = true
        CrashWatcher.handleException(NSException(name: .rangeException, reason: nil), markerURL: marker)
        CrashWatcher.writeSignalMarker(SIGSEGV, pc: 0, fp: 0, stackLow: 0, stackHigh: 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
}
