import XCTest
@testable import Umami

/// Holds the upload open until the test completes it.
final class HoldingUploader: EventUploader {
    var completions: [(Bool) -> Void] = []
    var cancels = 0
    func send(_ payloads: [UmamiPayload], to baseURL: URL, userAgent: String,
              completion: @escaping (Bool) -> Void) -> () -> Void {
        completions.append(completion)
        return { self.cancels += 1 }
    }
}

final class WithdrawalTests: XCTestCase {
    override func tearDown() {
        CrashWatcher.paused = false
        super.tearDown()
    }
    private func tempFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("umami-withdraw-\(UUID().uuidString).json")
    }
    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "umami.withdraw.\(UUID().uuidString)")!
    }
    private func config() -> Configuration {
        Configuration(websiteId: "w", host: "app.ios",
                      baseURL: URL(string: "https://x.test")!,
                      flushInterval: 3600, maxQueueSize: 500, batchSize: 20)
    }
    private func device() -> DeviceInfo {
        DeviceInfo(appVersion: "1.0", build: "1", osName: "iOS", osVersion: "18",
                   deviceModel: "iPhone", locale: "nb-NO", screen: "1x1")
    }
    private func client(_ file: URL, _ defaults: UserDefaults, _ uploader: EventUploader,
                        visitor: VisitorID = VisitorID(), marker: URL? = nil) -> UmamiClient {
        UmamiClient(config: config(), deviceInfo: device(), visitorId: visitor,
                    queue: EventQueue(fileURL: file, maxSize: 500), uploader: uploader,
                    defaults: defaults, crashMarkerURL: marker)
    }
    private func names(_ uploader: RecordingUploader) -> [String?] {
        uploader.captured.flatMap { $0.map(\.payload.name) }
    }

    /// Opt out, try a second event, restart on the same defaults and queue
    /// file, opt back in and flush. Returns what the restarted client sent.
    private func optOutRestartAndFlush(_ optOut: (UmamiClient) -> Void) -> [String?] {
        let file = tempFile(), defaults = makeDefaults()
        let first = client(file, defaults, RecordingUploader())
        first.track("before_opt_out")
        first.drainForTesting()

        optOut(first)
        first.track("blocked")
        first.drainForTesting()

        let uploader = RecordingUploader()
        let second = client(file, defaults, uploader)
        second.setEnabled(true)
        second.track("after_opt_in")
        second.flush()
        second.drainForTesting()
        second.drainForTesting()
        return names(uploader)
    }

    func testWithdrawConsentThenRestartAndReenableSendsNothingFromBefore() {
        XCTAssertEqual(optOutRestartAndFlush { $0.withdrawConsent() }, ["after_opt_in"])
    }

    /// `setEnabled(false)` stays a pause: queued events survive it.
    func testSetEnabledFalseIsAPauseThatKeepsTheQueue() {
        XCTAssertEqual(optOutRestartAndFlush { $0.setEnabled(false) },
                       ["before_opt_out", "after_opt_in"])
    }

    func testInFlightUploadIsCancelledAndItsLateResultIgnored() {
        let file = tempFile(), defaults = makeDefaults()
        let uploader = HoldingUploader()
        let c = client(file, defaults, uploader)
        c.track("in_flight")
        c.flush()
        c.drainForTesting()
        XCTAssertEqual(uploader.completions.count, 1)

        c.withdrawConsent()
        XCTAssertEqual(uploader.cancels, 1)

        // The cancelled request reports failure late; it must not start a backoff
        // or mark a later flight as finished.
        c.setEnabled(true)
        c.track("after")
        c.flush()
        c.drainForTesting()
        XCTAssertEqual(uploader.completions.count, 2)
        uploader.completions[1](true)
        c.drainForTesting()
        uploader.completions[0](false)
        c.drainForTesting()
        c.track("next")
        c.flush()
        c.drainForTesting()
        XCTAssertEqual(uploader.completions.count, 3, "stale failure must not delay the next flush")
    }

    func testWithdrawalDuringErrorConversionDropsTheEvent() {
        struct InterruptedError: CustomNSError {
            let interrupt: () -> Void
            var errorCode: Int {
                interrupt()
                return 1
            }
        }
        let uploader = RecordingUploader()
        let c = client(tempFile(), makeDefaults(), uploader)
        var interrupted = false
        c.error("before", InterruptedError {
            interrupted = true
            c.withdrawConsent()
            c.setEnabled(true)
        })
        XCTAssertTrue(interrupted)
        c.track("after")
        c.flush()
        c.drainForTesting()
        XCTAssertEqual(names(uploader), ["after"])
    }

    func testWithdrawalResetsBackoff() {
        let file = tempFile(), defaults = makeDefaults()
        let uploader = RecordingUploader()
        uploader.result = false
        let c = client(file, defaults, uploader)
        c.track("fails")
        c.flush()
        c.drainForTesting()
        c.drainForTesting()

        c.withdrawConsent()
        c.setEnabled(true)
        uploader.result = true
        c.track("after")
        c.flush()
        c.drainForTesting()
        XCTAssertEqual(names(uploader), ["fails", "after"])
    }

    /// The queue file can't be emptied (read-only folder): the next launch
    /// finishes the purge before anything is sent.
    func testDiskFailureIsFinishedOnNextLaunch() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("umami-ro-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? fm.removeItem(at: dir)
        }
        let file = dir.appendingPathComponent("queue.json"), defaults = makeDefaults()
        let first = client(file, defaults, RecordingUploader())
        first.track("before")
        first.drainForTesting()

        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        first.withdrawConsent()
        XCTAssertTrue(fm.fileExists(atPath: file.path))
        XCTAssertTrue(defaults.bool(forKey: UmamiClient.purgePendingKey))

        // Next launch, with a writable folder again.
        let recorder = RecordingUploader()
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        let second = client(file, defaults, recorder)
        XCTAssertFalse(defaults.bool(forKey: UmamiClient.purgePendingKey))
        second.setEnabled(true)
        second.flush()
        second.drainForTesting()
        XCTAssertEqual(names(recorder), [])
    }

    /// `Umami.withdrawConsent()` before `configure` leaves only the pending
    /// flag when it can't delete; the client built by `configure` purges.
    func testPendingPurgeFromBeforeConfigureRunsAtInit() {
        let file = tempFile(), defaults = makeDefaults()
        let first = client(file, defaults, RecordingUploader())
        first.track("old")
        first.drainForTesting()
        defaults.set(true, forKey: UmamiClient.purgePendingKey)

        let uploader = RecordingUploader()
        let second = client(file, defaults, uploader)
        second.flush()
        second.drainForTesting()
        XCTAssertEqual(names(uploader), [])
    }

    func testWithdrawalRotatesVisitor() {
        let visitor = VisitorID()
        let before = visitor.current()
        client(tempFile(), makeDefaults(), RecordingUploader(), visitor: visitor).withdrawConsent()
        XCTAssertNotEqual(visitor.current(), before)
    }

    func testWithdrawalDeletesCrashMarkerAndStopsNewOnes() {
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent("umami-withdraw-marker-\(UUID().uuidString)")
        CrashWatcher.prepare(markerURL: marker, device: device(), image: nil)
        CrashMarkerStore.write(CrashMarker(kind: .signal, name: "SIGSEGV", code: 11), to: marker)
        let c = client(tempFile(), makeDefaults(), RecordingUploader(), marker: marker)

        c.withdrawConsent()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        CrashWatcher.handleException(NSException(name: .rangeException, reason: nil), markerURL: marker)
        CrashWatcher.writeSignalMarker(SIGSEGV, pc: 0, fp: 0, stackLow: 0, stackHigh: 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    /// No screen seen before or during the withdrawn state reaches a crash
    /// marker written after a later opt-in.
    func testScreensBeforeAndDuringWithdrawalAreNotKeptForCrashes() {
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent("umami-withdraw-screen-\(UUID().uuidString)")
        CrashWatcher.prepare(markerURL: marker, device: device(), image: nil)
        let c = client(tempFile(), makeDefaults(), RecordingUploader(), marker: marker)
        c.screen("before")
        c.withdrawConsent()
        c.screen("during")
        c.setEnabled(true)

        CrashWatcher.handleException(NSException(name: .rangeException, reason: nil), markerURL: marker)
        let written = CrashMarkerStore.consume(at: marker)
        XCTAssertNotNil(written)
        XCTAssertNil(written?.screen)
    }

    func testReenableRetriesCleanupBeforeAcceptingNewEvents() throws {
        let file = tempFile(), marker = tempFile(), defaults = makeDefaults()
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
        let first = client(file, defaults, RecordingUploader(), marker: marker)
        first.withdrawConsent()
        first.setEnabled(true)
        XCTAssertFalse(first.isEnabled)
        try FileManager.default.removeItem(at: marker)
        first.setEnabled(true)
        XCTAssertTrue(first.isEnabled)
        first.track("new")
        first.drainForTesting()
        let recorder = RecordingUploader()
        let second = client(file, defaults, recorder, marker: marker)
        second.flush()
        second.drainForTesting()
        XCTAssertEqual(names(recorder), ["new"])
    }

    func testEnableBeforeConfigurationRequiresSuccessfulCleanup() throws {
        let defaults = makeDefaults(), file = tempFile(), marker = tempFile()
        defaults.set(true, forKey: UmamiClient.purgePendingKey)
        try Data("old".utf8).write(to: file)
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
        Umami.setBeforeConfigure(true, defaults: defaults, queue: file, marker: marker)
        XCTAssertFalse(EnabledFlag.get(defaults))
        XCTAssertTrue(CrashWatcher.paused)
        XCTAssertTrue(defaults.bool(forKey: UmamiClient.purgePendingKey))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.removeItem(at: marker)
        Umami.setBeforeConfigure(true, defaults: defaults, queue: file, marker: marker)
        XCTAssertTrue(EnabledFlag.get(defaults))
        XCTAssertFalse(CrashWatcher.paused)
        XCTAssertFalse(defaults.bool(forKey: UmamiClient.purgePendingKey))
    }
}
