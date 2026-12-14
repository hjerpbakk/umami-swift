import XCTest
@testable import Umami

/// Boundary tests for `UmamiClient.setVisitorID(_:)`. They check the visitor
/// id that reaches the uploader, the queue file, the defaults, and the
/// restart path. Each test uses its own defaults suite and queue file.
final class VisitorBoundaryTests: XCTestCase {
    private let accountA = "account-alpha-7f3"
    private let accountB = "account-beta-9c1"

    private func tempFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("umami-visitor-boundary-\(UUID().uuidString).json")
    }

    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "umami.visitor.boundary.\(UUID().uuidString)")!
    }

    private func config(batchSize: Int) -> Configuration {
        Configuration(websiteId: "w", host: "app.ios",
                      baseURL: URL(string: "https://x.test")!,
                      flushInterval: 3600, maxQueueSize: 500, batchSize: batchSize)
    }

    private func device() -> DeviceInfo {
        DeviceInfo(appVersion: "1.0", build: "1", osName: "iOS", osVersion: "18",
                   deviceModel: "iPhone", locale: "nb-NO", screen: "1x1")
    }

    /// A large batch size keeps tracked events queued until `flushNow` runs.
    private func makeClient(queue: EventQueue, defaults: UserDefaults,
                            uploader: RecordingUploader) -> UmamiClient {
        UmamiClient(config: config(batchSize: 100), deviceInfo: device(),
                    visitorId: VisitorID(), queue: queue, uploader: uploader,
                    defaults: defaults)
    }

    /// `flush` runs on the client's serial queue. The upload completion
    /// queues one more block, so a second drain lets that block finish.
    private func flushNow(_ client: UmamiClient) {
        client.flush()
        client.drainForTesting()
        client.drainForTesting()
    }

    private func sentPayloads(_ uploader: RecordingUploader) -> [UmamiPayload] {
        uploader.captured.flatMap { $0 }
    }

    private func isUUID(_ id: String) -> Bool {
        UUID(uuidString: id) != nil
    }

    // MARK: Custom id reaches future events

    func testCustomIDIsSentOnFutureEvents() {
        let uploader = RecordingUploader()
        let client = makeClient(queue: EventQueue(fileURL: tempFile(), maxSize: 500),
                                defaults: makeDefaults(), uploader: uploader)
        client.setVisitorID(accountA)
        client.track("checkout_done")
        flushNow(client)

        let sent = sentPayloads(uploader)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent[0].payload.id, accountA)
    }

    func testBlankIDIsNotUsed() {
        let uploader = RecordingUploader()
        let client = makeClient(queue: EventQueue(fileURL: tempFile(), maxSize: 500),
                                defaults: makeDefaults(), uploader: uploader)
        client.setVisitorID("")
        client.track("blank_empty")
        flushNow(client)
        client.setVisitorID("   ")
        client.track("blank_spaces")
        flushNow(client)

        let sent = sentPayloads(uploader)
        XCTAssertEqual(sent.count, 2)
        for payload in sent {
            XCTAssertTrue(isUUID(payload.payload.id), "blank id must not be sent: \(payload.payload.id)")
        }
    }

    // MARK: nil resets to a fresh rotating visitor

    func testNilResetsToFreshRotatingVisitor() {
        let uploader = RecordingUploader()
        let client = makeClient(queue: EventQueue(fileURL: tempFile(), maxSize: 500),
                                defaults: makeDefaults(), uploader: uploader)
        client.setVisitorID(accountA)
        client.setVisitorID(nil)
        client.track("after_reset")
        flushNow(client)

        let sent = sentPayloads(uploader)
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(isUUID(sent[0].payload.id))
        XCTAssertNotEqual(sent[0].payload.id, accountA)
    }

    func testLogoutAfterAccountSwitchReturnsToAnonymous() {
        let uploader = RecordingUploader()
        let client = makeClient(queue: EventQueue(fileURL: tempFile(), maxSize: 500),
                                defaults: makeDefaults(), uploader: uploader)
        client.setVisitorID(accountA)
        client.setVisitorID(accountB)
        client.setVisitorID(nil)
        client.track("signed_out")
        flushNow(client)

        let sent = sentPayloads(uploader)
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(isUUID(sent[0].payload.id))
        XCTAssertNotEqual(sent[0].payload.id, accountA)
        XCTAssertNotEqual(sent[0].payload.id, accountB)
    }

    // MARK: Changing the id

    func testChangingIDDiscardsUnsentCustomEvents() {
        let uploader = RecordingUploader()
        let queue = EventQueue(fileURL: tempFile(), maxSize: 500)
        let client = makeClient(queue: queue, defaults: makeDefaults(), uploader: uploader)
        client.setVisitorID(accountA)
        client.track("cart_add")
        client.drainForTesting()
        XCTAssertEqual(queue.count, 1)

        client.setVisitorID(accountB)
        client.drainForTesting()
        XCTAssertEqual(queue.count, 0)

        client.track("cart_view")
        flushNow(client)

        let sent = sentPayloads(uploader)
        XCTAssertEqual(sent.map { $0.payload.name ?? "" }, ["cart_view"])
        XCTAssertEqual(sent.map { $0.payload.id }, [accountB])
    }

    func testChangingIDKeepsPriorAnonymousEventsAnonymous() {
        let uploader = RecordingUploader()
        let client = makeClient(queue: EventQueue(fileURL: tempFile(), maxSize: 500),
                                defaults: makeDefaults(), uploader: uploader)
        client.track("home_view")
        client.setVisitorID(accountA)
        flushNow(client)

        let sent = sentPayloads(uploader)
        XCTAssertEqual(sent.map { $0.payload.name ?? "" }, ["home_view"])
        XCTAssertTrue(isUUID(sent[0].payload.id))
        XCTAssertNotEqual(sent[0].payload.id, accountA)
        XCTAssertNotEqual(sent[0].payload.id, accountB)
    }

    func testAccountSwitchDoesNotLeakPreviousAccount() {
        let uploader = RecordingUploader()
        let client = makeClient(queue: EventQueue(fileURL: tempFile(), maxSize: 500),
                                defaults: makeDefaults(), uploader: uploader)
        client.setVisitorID(accountA)
        client.track("a_event")
        flushNow(client)
        client.setVisitorID(accountB)
        client.track("b_event")
        flushNow(client)

        let sent = sentPayloads(uploader)
        XCTAssertEqual(sent.map { $0.payload.name ?? "" }, ["a_event", "b_event"])
        XCTAssertEqual(sent.map { $0.payload.id }, [accountA, accountB])
    }

    // MARK: Disabled assignment

    func testAccountChangeDuringErrorConversion() {
        struct SwitchingError: CustomNSError {
            let switchAccount: () -> Void
            var errorCode: Int {
                switchAccount()
                return 1
            }
        }
        let uploader = RecordingUploader()
        let client = makeClient(queue: EventQueue(fileURL: tempFile(), maxSize: 500),
                                defaults: makeDefaults(), uploader: uploader)
        client.setVisitorID(accountA)
        client.error("previous", SwitchingError { client.setVisitorID(self.accountB) })
        client.track("next")
        flushNow(client)
        XCTAssertEqual(sentPayloads(uploader).map { $0.payload.id }, [accountB])
    }

    func testAssignmentWhileDisabledIsIgnored() {
        let uploader = RecordingUploader()
        let defaults = makeDefaults()
        let client = makeClient(queue: EventQueue(fileURL: tempFile(), maxSize: 500),
                                defaults: defaults, uploader: uploader)
        EnabledFlag.set(false, defaults)
        client.setVisitorID(accountA)
        EnabledFlag.set(true, defaults)
        client.track("after_enable")
        flushNow(client)

        let sent = sentPayloads(uploader)
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(isUUID(sent[0].payload.id))
        XCTAssertNotEqual(sent[0].payload.id, accountA)
    }

    // MARK: Custom events never persist

    func testCustomEventsNeverReachTheQueueFile() {
        let file = tempFile()
        let client = makeClient(queue: EventQueue(fileURL: file, maxSize: 500),
                                defaults: makeDefaults(), uploader: RecordingUploader())
        client.setVisitorID(accountA)
        client.track("queued_custom")
        client.drainForTesting()
        let pending = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        XCTAssertFalse(pending.contains(accountA))
        XCTAssertFalse(pending.contains("queued_custom"))
        // An anonymous event persists the whole queue file. The custom event
        // must not ride along in it.
        client.setVisitorID(nil)
        client.track("queued_anon")
        client.drainForTesting()

        let onDisk = (try? Data(contentsOf: file)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        XCTAssertFalse(onDisk.contains(accountA))
        XCTAssertFalse(onDisk.contains("queued_custom"))
        XCTAssertTrue(onDisk.contains("queued_anon"))
    }

    func testCustomIDNeverReachesDefaults() {
        let defaults = makeDefaults()
        let client = makeClient(queue: EventQueue(fileURL: tempFile(), maxSize: 500),
                                defaults: defaults, uploader: RecordingUploader())
        client.setVisitorID(accountA)
        client.track("defaults_probe")
        client.drainForTesting()

        let stored = defaults.dictionaryRepresentation().values.map { String(describing: $0) }
        XCTAssertFalse(stored.contains(where: { $0.contains(accountA) }))
    }

    // MARK: Restart

    func testRestartDoesNotRestoreCustomID() {
        let file = tempFile()
        let defaults = makeDefaults()
        let first = makeClient(queue: EventQueue(fileURL: file, maxSize: 500),
                               defaults: defaults, uploader: RecordingUploader())
        first.setVisitorID(accountA)
        first.track("restart_custom")
        first.drainForTesting()

        // Simulated relaunch: new client, same queue file and defaults.
        let restartQueue = EventQueue(fileURL: file, maxSize: 500)
        let restartUploader = RecordingUploader()
        let second = makeClient(queue: restartQueue, defaults: defaults, uploader: restartUploader)
        XCTAssertEqual(restartQueue.count, 0)

        second.track("restart_anon")
        flushNow(second)

        let sent = sentPayloads(restartUploader)
        XCTAssertEqual(sent.map { $0.payload.name ?? "" }, ["restart_anon"])
        XCTAssertTrue(isUUID(sent[0].payload.id))
        XCTAssertNotEqual(sent[0].payload.id, accountA)
    }

    func testRestartKeepsPriorAnonymousQueuedEvents() {
        let file = tempFile()
        let defaults = makeDefaults()
        let first = makeClient(queue: EventQueue(fileURL: file, maxSize: 500),
                               defaults: defaults, uploader: RecordingUploader())
        first.track("restart_anon_before")
        first.setVisitorID(accountA)
        first.track("restart_custom")
        first.drainForTesting()

        let restartQueue = EventQueue(fileURL: file, maxSize: 500)
        XCTAssertEqual(restartQueue.count, 1)
        let restartUploader = RecordingUploader()
        let second = makeClient(queue: restartQueue, defaults: defaults, uploader: restartUploader)
        flushNow(second)

        let sent = sentPayloads(restartUploader)
        XCTAssertEqual(sent.map { $0.payload.name ?? "" }, ["restart_anon_before"])
        XCTAssertTrue(isUUID(sent[0].payload.id))
        XCTAssertNotEqual(sent[0].payload.id, accountA)
    }

    func testEachRequestHasOneVisitor() {
        let uploader = RecordingUploader()
        let client = makeClient(queue: EventQueue(fileURL: tempFile(), maxSize: 500),
                                defaults: makeDefaults(), uploader: uploader)
        client.track("before")
        client.setVisitorID(accountA)
        client.track("after")
        flushNow(client)
        client.drainForTesting()
        XCTAssertEqual(uploader.captured.map { $0.count }, [1, 1])
        XCTAssertEqual(uploader.captured.last?.first?.payload.id, accountA)
    }

    func testResetDoesNotReuseEarlierTemporarySession() {
        let uploader = RecordingUploader()
        let client = makeClient(queue: EventQueue(fileURL: tempFile(), maxSize: 500),
                                defaults: makeDefaults(), uploader: uploader)
        client.track("before")
        client.setVisitorID(nil)
        client.track("after")
        flushNow(client)
        XCTAssertEqual(sentPayloads(uploader).map { $0.payload.name }, ["after"])
    }

    func testInterruptedResetCannotReloadOldSession() {
        let file = tempFile()
        let defaults = makeDefaults()
        EventQueue(fileURL: file, maxSize: 10).append(Event(name: "old", data: [:]))
        defaults.set(true, forKey: UmamiClient.resetPending)
        let uploader = RecordingUploader()
        let client = makeClient(queue: EventQueue(fileURL: file, maxSize: 10),
                                defaults: defaults, uploader: uploader)
        flushNow(client)
        XCTAssertTrue(uploader.captured.isEmpty)
        XCTAssertFalse(defaults.bool(forKey: UmamiClient.resetPending))
    }

    func testLateFailureCannotDelayNewAccount() {
        final class Delayed: EventUploader {
            var cancelled = false
            var results: [(Bool) -> Void] = []
            func send(_ payloads: [UmamiPayload], to baseURL: URL, userAgent: String,
                      completion: @escaping (Bool) -> Void) -> () -> Void {
                results.append(completion)
                return { self.cancelled = true }
            }
        }
        let uploader = Delayed()
        let client = UmamiClient(config: config(batchSize: 1), deviceInfo: device(), visitorId: VisitorID(),
                                 queue: EventQueue(fileURL: tempFile(), maxSize: 10), uploader: uploader,
                                 defaults: makeDefaults())
        client.setVisitorID(accountA)
        client.track("old")
        client.setVisitorID(accountB)
        XCTAssertTrue(uploader.cancelled)
        uploader.results.first?(false)
        client.track("new")
        client.drainForTesting()
        XCTAssertEqual(uploader.results.count, 2)
    }

    func testSwitchWhilePausedForgetsBothAccounts() {
        let uploader = RecordingUploader()
        let client = makeClient(queue: EventQueue(fileURL: tempFile(), maxSize: 500),
                                defaults: makeDefaults(), uploader: uploader)
        client.setVisitorID(accountA)
        client.track("old")
        client.setEnabled(false)
        client.setVisitorID(accountB)
        client.setEnabled(true)
        client.track("new")
        flushNow(client)
        let sent = sentPayloads(uploader)
        XCTAssertEqual(sent.map { $0.payload.name }, ["new"])
        XCTAssertTrue(isUUID(sent.first?.payload.id ?? ""))
    }
}
