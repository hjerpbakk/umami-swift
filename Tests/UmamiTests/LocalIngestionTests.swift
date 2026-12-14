import XCTest
@testable import Umami

final class LocalIngestionTests: XCTestCase {
    func testDisposableServer() throws {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env["UMAMI_TEST_PORT"], let port = UInt16(raw), port != 0,
              let website = env["UMAMI_TEST_SITE"], UUID(uuidString: website) != nil else {
            throw XCTSkip("Run scripts/test-ingestion.sh to start the disposable server")
        }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        let config = Configuration(websiteId: website, host: "app.test", baseURL: url,
                                   flushInterval: 60, maxQueueSize: 10, batchSize: 3)
        let device = DeviceInfo(appVersion: "1", build: "1", osName: "iOS", osVersion: "18.5",
                                deviceModel: "iPhone", locale: "en", screen: "1x1")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = UmamiClient(config: config, deviceInfo: device, visitorId: VisitorID(),
                                 queue: EventQueue(fileURL: file, maxSize: 10),
                                 uploader: NetworkUploader(session: session),
                                 defaults: defaults)
        let sent = expectation(description: "batch sent")
        client.onUploadFinished = { success in
            XCTAssertTrue(success)
            sent.fulfill()
        }
        client.setEnabled(false)
        client.track("refused")
        client.setEnabled(true)
        client.screen("/fixture")
        client.track("first")
        client.track("second")
        wait(for: [sent], timeout: 20)
        client.drainForTesting()
    }
}
