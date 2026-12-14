import XCTest
@testable import Umami

final class UploaderTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.handler = nil
        MockURLProtocol.lastRequest = nil
        MockURLProtocol.lastBody = nil
        super.tearDown()
    }

    private func samplePayload() -> UmamiPayload {
        UmamiPayload(payload: .init(website: "w", hostname: "h", id: "i",
            name: "n", title: nil, url: "/", language: "nb-NO", screen: "1x1", data: [:]))
    }

    func testPostsBatchWithHeaders() {
        MockURLProtocol.handler = { _ in
            (HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 200,
                             httpVersion: nil, headerFields: nil)!, Data())
        }
        let uploader = NetworkUploader(session: MockURLProtocol.session())
        let exp = expectation(description: "sent")
        uploader.send([samplePayload()], to: URL(string: "https://x.test")!,
                      userAgent: "UA/1.0") { success in
            XCTAssertTrue(success)
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2)

        let req = MockURLProtocol.lastRequest!
        XCTAssertEqual(req.url?.absoluteString, "https://x.test/api/batch")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertFalse(req.httpShouldHandleCookies)
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(req.value(forHTTPHeaderField: "User-Agent"), "UA/1.0")

        let body = try! JSONSerialization.jsonObject(with: MockURLProtocol.lastBody!) as! [Any]
        XCTAssertEqual(body.count, 1)
    }

    func testNon2xxIsFailure() {
        MockURLProtocol.handler = { _ in
            (HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 500,
                             httpVersion: nil, headerFields: nil)!, Data())
        }
        let uploader = NetworkUploader(session: MockURLProtocol.session())
        let exp = expectation(description: "failed")
        uploader.send([samplePayload()], to: URL(string: "https://x.test")!,
                      userAgent: "UA/1.0") { success in
            XCTAssertFalse(success)
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2)
    }

    func testMinimalClientRequest() throws {
        let config = Configuration(websiteId: "w", host: "app", baseURL: URL(string: "https://x.test")!,
                                   flushInterval: 3600, maxQueueSize: 10, batchSize: 10,
                                   includeDeviceMetadata: false)
        let device = DeviceInfo(appVersion: "1", build: "2", osName: "iOS", osVersion: "18.5",
                                deviceModel: "iPhone", locale: "nb-NO", screen: "1x1")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let queue = EventQueue(fileURL: file, maxSize: 10)
        queue.append(Event(name: "error_app_crashed", url: "/private",
                           data: ["build": "3", "last_screen": "/private", "error_code": 5]))
        let client = UmamiClient(config: config, deviceInfo: device, visitorId: VisitorID(), queue: queue,
                                 uploader: NetworkUploader(session: MockURLProtocol.session()),
                                 defaults: UserDefaults(suiteName: "umami.request.\(UUID())")!)
        MockURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
        }
        let sent = expectation(description: "sent")
        client.onUploadFinished = { _ in sent.fulfill() }
        client.track("example", ["count": 3])
        client.flush()
        wait(for: [sent], timeout: 2)
        let request = try XCTUnwrap(MockURLProtocol.lastRequest)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Language"), "*")
        let ua = try XCTUnwrap(request.value(forHTTPHeaderField: "User-Agent"))
        XCTAssertTrue(ua.contains("Safari/"))
        XCTAssertFalse(ua.contains("iPhone"))
        XCTAssertFalse(ua.contains("18.5"))
        let body = try XCTUnwrap(MockURLProtocol.lastBody)
        let events = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [[String: Any]])
        XCTAssertEqual(events.count, 2)
        for event in events {
            let payload = try XCTUnwrap(event["payload"] as? [String: Any])
            XCTAssertNil(payload["screen"])
            XCTAssertNil(payload["language"])
            XCTAssertEqual(payload["url"] as? String, "/")
            let data = try XCTUnwrap(payload["data"] as? [String: Int])
            XCTAssertEqual(data, payload["name"] as? String == "example" ? ["count": 3] : ["error_code": 5])
        }
    }
}
