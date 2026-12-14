import XCTest
import UmamiCrashes

final class StandaloneCrashTests: XCTestCase {
    func testReadExistingReportWithoutInstallingHandlers() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try "signal:SIGABRT:6".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(CrashReports.consume(at: file)?.name, "SIGABRT")
        XCTAssertNil(CrashReports.consume(at: file))
    }

    func testRejectsRemoteMarkerURL() throws {
        let url = try XCTUnwrap(URL(string: "https://example.invalid/marker"))
        XCTAssertFalse(CrashReports.install(at: url))
    }
}
