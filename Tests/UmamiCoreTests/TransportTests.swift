import XCTest
@testable import UmamiCore

private final class Stub: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> Int)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let code = Self.handler?(request) ?? 500
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class TransportTests: XCTestCase {
    override func tearDown() {
        Stub.handler = nil
        super.tearDown()
    }

    private func client(_ delivery: Configuration.Delivery) -> AnalyticsClient {
        let url = URL(string: "http://127.0.0.1:12345")!
        var config = Configuration(websiteID: UUID(), hostname: "app.test", baseURL: url)
        config.events = ["one": [:], "two": [:]]
        config.delivery = delivery
        config.capacity = 2
        let options = URLSessionConfiguration.ephemeral
        options.protocolClasses = [Stub.self]
        return AnalyticsClient(config, session: Transport.session(configuration: options), now: { Date() })
    }

    func testDeniedAndInspectNeverUpload() {
        let unexpected = expectation(description: "no upload")
        unexpected.isInverted = true
        Stub.handler = { _ in unexpected.fulfill(); return 200 }
        let denied = client(.loopback)
        denied.track("one")
        denied.flush()
        let inspect = client(.inspect)
        inspect.updateConsent(.usage)
        inspect.track("one")
        inspect.flush()
        wait(for: [unexpected], timeout: 0.1)
        XCTAssertEqual(inspect.preview().count, 1)
    }

    func testRejectionContinuesWithNextEvent() {
        let calls = expectation(description: "two separate requests")
        calls.expectedFulfillmentCount = 2
        Stub.handler = { request in
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Language"), "*")
            XCTAssertEqual(request.url?.host, "127.0.0.1")
            calls.fulfill()
            return 422
        }
        let client = client(.loopback)
        client.updateConsent(.usage)
        client.track("one")
        client.track("two")
        client.flush()
        wait(for: [calls], timeout: 2)
        client.updateConsent(.denied)
    }

    func testFullQueueStillBacksOffOnRateLimit() {
        let first = expectation(description: "rate limited")
        let extra = expectation(description: "no immediate retry")
        extra.isInverted = true
        let client = client(.loopback)
        client.updateConsent(.usage)
        var requests = 0
        Stub.handler = { _ in
            requests += 1
            if requests == 1 {
                client.track("two")
                client.track("two")
                first.fulfill()
            } else {
                extra.fulfill()
            }
            return 429
        }
        client.track("one")
        client.flush()
        wait(for: [first, extra], timeout: 0.3)
        client.updateConsent(.denied)
    }
}
