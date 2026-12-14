import XCTest
@testable import Umami

final class DeliveryTests: XCTestCase {
    func testExpiryAcrossRestartAndWhileOffline() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var date = Date()
        let first = EventQueue(fileURL: file, maxSize: 10, maximumAge: 60, now: { date })
        first.append(Event(name: "old", data: [:]))
        date.addTimeInterval(30)
        first.append(Event(name: "new", data: [:]))
        date.addTimeInterval(30)
        let second = EventQueue(fileURL: file, maxSize: 10, maximumAge: 60, now: { date })
        XCTAssertEqual(second.peekBatch(10).map(\.name), ["new"])
        date.addTimeInterval(30)
        XCTAssertEqual(second.count, 0)
        XCTAssertEqual(EventQueue(fileURL: file, maxSize: 10).count, 0)
    }

    func testUndatedLegacyRecordsRequireExplicitRetentionPolicy() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var event = Event(name: "legacy", data: [:])
        event.queuedAt = nil
        try JSONEncoder().encode([event]).write(to: file)
        XCTAssertEqual(EventQueue(fileURL: file, maxSize: 10).count, 1)
        XCTAssertEqual(EventQueue(fileURL: file, maxSize: 10, maximumAge: 60).count, 0)
    }

    func testStatusClassification() {
        for code in [301, 307, 401, 403, 404, 408, 425, 429, 500, 503] { XCTAssertEqual(UploadResult.classify(code), .retry) }
        for code in [400, 413, 422] { XCTAssertEqual(UploadResult.classify(code), .rejected) }
        XCTAssertEqual(UploadResult.classify(204), .delivered)
    }

    func testRejectedBatchDoesNotLoseValidNeighbour() {
        final class Rejecting: EventUploader {
            var batches: [[String]] = []
            func send(_ payloads: [UmamiPayload], to baseURL: URL, userAgent: String,
                      completion: @escaping (UploadResult) -> Void) {
                let names = payloads.compactMap { $0.payload.name }
                batches.append(names)
                completion(names.contains("bad") ? .rejected : .delivered)
            }
        }
        let uploader = Rejecting()
        let config = Configuration(websiteId: "w", host: "app", baseURL: URL(string: "https://x.test")!,
                                   flushInterval: 60, maxQueueSize: 10, batchSize: 2)
        let queue = EventQueue(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                               maxSize: 10)
        let client = UmamiClient(config: config, deviceInfo: .current(), visitorId: VisitorID(),
                                 queue: queue, uploader: uploader, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let sent = expectation(description: "valid event")
        client.onUploadFinished = { if $0 { sent.fulfill() } }
        client.track("bad")
        client.track("good")
        wait(for: [sent], timeout: 2)
        client.drainForTesting()
        XCTAssertEqual(queue.count, 0)
        XCTAssertEqual(uploader.batches, [["bad", "good"], ["bad"], ["good"]])
    }

    func testInvalidAgeCannotWriteAndClockCorrectionDoesNotDiscard() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for limit in [0.0, -1.0, .nan, .infinity] {
            let queue = EventQueue(fileURL: file, maxSize: 10, maximumAge: limit)
            queue.append(Event(name: "never", data: [:]))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
        var now = Date()
        let queue = EventQueue(fileURL: file, maxSize: 10, maximumAge: 60, now: { now })
        queue.append(Event(name: "keep", data: [:]))
        now.addTimeInterval(-2)
        XCTAssertEqual(queue.count, 1)
    }
}
