import XCTest
@testable import UmamiCore

final class ClientTests: XCTestCase {
    private func policy() -> Configuration {
        var config = Configuration(websiteID: UUID(), hostname: "app.test",
                                   baseURL: URL(string: "https://example.invalid")!)
        config.events = ["play": ["mode": .choice(["manual"]), "n": .count(1...4), "ok": .flag],
                         "app_started": [:]]
        config.screens = ["/", "/library"]
        return config
    }

    private func payload(_ client: AnalyticsClient) throws -> [String: Any] {
        let data = try XCTUnwrap(client.preview().last)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(json["payload"] as? [String: Any])
    }

    func testDefaultsAndNoReplay() {
        var config = policy()
        XCTAssertFalse(config.permitsUpload)
        config.automaticEvents = [.launch]
        let client = AnalyticsClient(config)
        XCTAssertFalse(client.track("play"))
        XCTAssertFalse(client.screen("/library"))
        client.updateConsent(.usage)
        XCTAssertTrue(client.preview().isEmpty)
        XCTAssertTrue(client.track("play"))
        client.updateConsent(.denied)
        XCTAssertTrue(client.preview().isEmpty)
    }

    func testSchemaAndAttribution() throws {
        var config = policy()
        config.consent = .usage
        config.metadata = ["platform": .choice("iOS")]
        let client = AnalyticsClient(config)
        XCTAssertTrue(client.preview().isEmpty)
        XCTAssertFalse(client.track("unknown"))
        XCTAssertFalse(client.track("play", ["mode": .choice("unsafe")]))
        XCTAssertFalse(client.track("play", ["n": .count(5)]))
        XCTAssertFalse(client.track("play", ["ok": .count(1)]))
        XCTAssertFalse(client.track("play", ["token": .choice("private")]))
        XCTAssertTrue(client.screen("/library"))
        XCTAssertFalse(client.screen("/library?q=private"))
        XCTAssertTrue(client.track("play", ["mode": .choice("manual"), "n": .count(2), "ok": .flag(true)]))
        let event = try payload(client)
        XCTAssertEqual(event["url"] as? String, "/library")
        XCTAssertNil(event["language"])
        XCTAssertNil(event["screen"])
        XCTAssertEqual((event["data"] as? [String: Any])?["platform"] as? String, "iOS")
        XCTAssertEqual(client.preview().count, 2)
    }

    func testIndependentVisitorsAndTransitions() throws {
        var config = policy()
        config.consent = .usage
        config.automaticEvents = [.launch]
        let a = AnalyticsClient(config), b = AnalyticsClient(config)
        XCTAssertEqual(a.preview().count, 2)
        let previous = try payload(a)["id"] as? String
        XCTAssertNotEqual(previous, try payload(b)["id"] as? String)
        a.screen("/library")
        let installation = UUID(), account = UUID()
        a.updateConsent(.installation(installation))
        XCTAssertTrue(a.preview().isEmpty)
        a.track("play")
        XCTAssertEqual(try payload(a)["url"] as? String, "/")
        XCTAssertEqual(try payload(a)["id"] as? String, installation.uuidString.lowercased())
        a.updateConsent(.account(account))
        XCTAssertTrue(a.preview().isEmpty)
        a.track("play")
        XCTAssertEqual(try payload(a)["id"] as? String, account.uuidString.lowercased())
        a.updateConsent(.usage)
        a.track("play")
        XCTAssertNotEqual(try payload(a)["id"] as? String, previous)
        XCTAssertEqual(b.preview().count, 2)
    }

    func testExpirationAndCapacity() {
        final class Clock: @unchecked Sendable { var date = Date() }
        let clock = Clock()
        var config = policy()
        config.consent = .usage
        config.capacity = 1
        config.maximumAge = 5
        let client = AnalyticsClient(config, session: Transport.session(), now: { clock.date })
        client.track("play")
        client.track("play")
        XCTAssertEqual(client.preview().count, 1)
        clock.date.addTimeInterval(5)
        XCTAssertTrue(client.preview().isEmpty)
    }

    func testTransportGuardrails() {
        var config = policy()
        config.delivery = .loopback
        XCTAssertFalse(config.permitsUpload)
        config.delivery = .production
        #if DEBUG
        XCTAssertFalse(config.permitsUpload)
        #else
        XCTAssertTrue(config.permitsUpload)
        #endif
        let request = Transport.request(Data(), baseURL: config.baseURL)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Language"), "*")
        XCTAssertEqual(request.url?.path, "/api/send")
        for code in [401, 403, 404, 408, 425, 429, 500, 503] {
            XCTAssertTrue(Transport.shouldRetry(status: code, failed: false))
        }
        for code in [200, 307, 400, 413, 422] {
            XCTAssertFalse(Transport.shouldRetry(status: code, failed: false))
        }
    }
}
