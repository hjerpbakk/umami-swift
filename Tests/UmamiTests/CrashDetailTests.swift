import XCTest
@testable import Umami

/// The details that make a crash report debuggable: the version and build
/// that crashed, the last screen, and code offsets inside the app binary.
final class CrashDetailTests: XCTestCase {
    private func tempMarker() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("umami-crash-\(UUID().uuidString)")
    }
    private func device(version: String = "2026.3", build: String = "42") -> DeviceInfo {
        DeviceInfo(appVersion: version, build: build, osName: "iOS", osVersion: "18",
                   deviceModel: "iPhone", locale: "nb-NO", screen: "1x1")
    }
    private let image = CrashImage(start: 0x1_0000_0000, end: 0x1_0010_0000,
                                   uuid: "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0")

    override func tearDown() {
        CrashWatcher.prepare(markerURL: tempMarker(), device: device(), image: nil)
        CrashWatcher.noteScreen("/")
        super.tearDown()
    }

    // MARK: Marker format

    func testFullMarkerRoundTrips() {
        let url = tempMarker()
        let marker = CrashMarker(kind: .signal, name: "SIGTRAP", code: 5,
                                 appVersion: "2026.3", build: "42",
                                 image: image.uuid, screen: "/settings",
                                 frames: [0x1a2b4, 0x1c000])
        CrashMarkerStore.write(marker, to: url)

        XCTAssertEqual(CrashMarkerStore.consume(at: url), marker)
    }

    func testOldOneLineMarkerStillParses() throws {
        let url = tempMarker()
        try "signal:SIGSEGV:11".write(to: url, atomically: true, encoding: .utf8)

        XCTAssertEqual(CrashMarkerStore.consume(at: url),
                       CrashMarker(kind: .signal, name: "SIGSEGV", code: 11))
    }

    // MARK: Signal path

    func testSignalMarkerCarriesVersionBuildScreenAndOffsets() {
        let url = tempMarker()
        CrashWatcher.prepare(markerURL: url, device: device(), image: image)
        CrashWatcher.noteScreen("/settings")

        // A stack of two frames: fp -> (next fp, return address).
        let stack = UnsafeMutablePointer<UInt>.allocate(capacity: 8)
        defer { stack.deallocate() }
        let base = UInt(bitPattern: stack)
        let step = UInt(MemoryLayout<UInt>.size)
        stack[0] = base + 4 * step          // next fp
        stack[1] = image.start + 0x2000      // return address in the image
        stack[4] = 0                         // end of chain
        stack[5] = 0
        CrashWatcher.writeSignalMarker(SIGTRAP, pc: image.start + 0x1a2b4, fp: base,
                                       stackLow: base, stackHigh: base + 8 * step)

        let marker = CrashMarkerStore.consume(at: url)
        XCTAssertEqual(marker?.name, "SIGTRAP")
        XCTAssertEqual(marker?.appVersion, "2026.3")
        XCTAssertEqual(marker?.build, "42")
        XCTAssertEqual(marker?.image, image.uuid)
        XCTAssertEqual(marker?.screen, "/settings")
        // The pc as it is, return addresses minus one so they map to the call.
        XCTAssertEqual(marker?.frames, [0x1a2b4, 0x1fff])
    }

    func testFrameWalkSkipsAddressesOutsideTheImageAndStopsOutsideTheStack() {
        let stack = UnsafeMutablePointer<UInt>.allocate(capacity: 8)
        defer { stack.deallocate() }
        let base = UInt(bitPattern: stack)
        let step = UInt(MemoryLayout<UInt>.size)
        stack[0] = base + 2 * step
        stack[1] = 0x7fff_0000_1000           // a system library, skipped
        stack[2] = 0xdead_0000                // outside the stack: the walk stops
        stack[3] = image.start + 0x3001
        let out = UnsafeMutablePointer<UInt>.allocate(capacity: 8)
        defer { out.deallocate() }

        let count = CrashWatcher.walkFrames(pc: 0x7fff_0000_2000, fp: base,
                                            stackLow: base, stackHigh: base + 8 * step,
                                            image: image, into: out, capacity: 8)

        XCTAssertEqual(Array(UnsafeBufferPointer(start: out, count: count)), [0x3000])
    }

    // MARK: Exception path

    func testExceptionMarkerKeepsOnlyOffsetsInsideTheImage() {
        let url = tempMarker()
        CrashWatcher.prepare(markerURL: url, device: device(), image: image)
        CrashWatcher.noteScreen("/game")
        let exception = NSException(name: .rangeException, reason: "secret", userInfo: nil)

        CrashWatcher.handleException(exception, markerURL: url,
                                     returnAddresses: [0x7fff_0000_1000, image.start + 0x4001])

        let marker = CrashMarkerStore.consume(at: url)
        XCTAssertEqual(marker?.name, "NSRangeException")
        XCTAssertEqual(marker?.screen, "/game")
        XCTAssertEqual(marker?.appVersion, "2026.3")
        XCTAssertEqual(marker?.frames, [0x4000])
    }

    func testCrashMarkerOmitsAppAndDeviceDetailsWhenOptedOut() {
        let url = tempMarker()
        CrashWatcher.prepare(markerURL: url, device: device(), image: image,
                             includeDeviceMetadata: false)
        CrashWatcher.noteScreen("/private-screen")
        let exception = NSException(name: .rangeException, reason: "secret", userInfo: nil)
        CrashWatcher.handleException(exception, markerURL: url,
                                     returnAddresses: [image.start + 0x4001])

        let marker = CrashMarkerStore.consume(at: url)
        XCTAssertEqual(marker?.name, "NSRangeException")
        XCTAssertNil(marker?.appVersion)
        XCTAssertNil(marker?.build)
        XCTAssertNil(marker?.image)
        XCTAssertNil(marker?.screen)
        XCTAssertTrue(marker?.frames.isEmpty == true)
    }

    func testMinimalSignalMarker() throws {
        let url = tempMarker()
        CrashWatcher.prepare(markerURL: url, device: device(), image: image, includeDeviceMetadata: false)
        CrashWatcher.noteScreen("/settings")
        CrashWatcher.writeSignalMarker(SIGSEGV, pc: image.start + 1, fp: 0, stackLow: 0, stackHigh: 0)
        let marker = try XCTUnwrap(CrashMarkerStore.consume(at: url))
        XCTAssertNil(marker.appVersion)
        XCTAssertNil(marker.build)
        XCTAssertNil(marker.image)
        XCTAssertNil(marker.screen)
        XCTAssertTrue(marker.frames.isEmpty)
    }

    // MARK: Image lookup

    func testCurrentImageContainsThisCode() throws {
        let image = try XCTUnwrap(CrashImage.containing(#dsohandle))
        let address = UInt(bitPattern: #dsohandle)
        XCTAssertEqual(image.start, address)
        XCTAssertGreaterThan(image.end, image.start)
        XCTAssertNotNil(UUID(uuidString: image.uuid))
    }

    // MARK: Report

    func testReportUsesTheCrashedVersionAndLastScreen() {
        let markerURL = tempMarker()
        CrashMarkerStore.write(CrashMarker(kind: .signal, name: "SIGTRAP", code: 5,
                                           appVersion: "2026.2", build: "40",
                                           image: image.uuid, screen: "/settings",
                                           frames: [0x1a2b4, 0x1fff]), to: markerURL)
        let queue = EventQueue(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("umami-q-\(UUID().uuidString).json"), maxSize: 500)
        let client = UmamiClient(config: Configuration(websiteId: "w", host: "app.ios",
                                                       baseURL: URL(string: "https://x.test")!,
                                                       flushInterval: 3600, maxQueueSize: 500,
                                                       batchSize: 20),
                                 deviceInfo: device(version: "2026.3", build: "42"),
                                 visitorId: VisitorID(), queue: queue,
                                 uploader: RecordingUploader(),
                                 defaults: UserDefaults(suiteName: "umami.detail.\(UUID().uuidString)")!,
                                 crashMarkerURL: markerURL)
        client.start()
        client.drainForTesting()

        let crash = queue.peekBatch(1)[0]
        XCTAssertEqual(crash.name, "error_app_crashed")
        XCTAssertEqual(crash.url, "/settings")
        XCTAssertEqual(crash.data["last_screen"], .string("/settings"))
        XCTAssertEqual(crash.data["app_version"], .string("2026.2"))
        XCTAssertEqual(crash.data["build"], .string("40"))
        XCTAssertEqual(crash.data["crash_image"], .string(image.uuid))
        XCTAssertEqual(crash.data["crash_frames"], .string("0x1a2b4 0x1fff"))
    }

    func testOptedOutCrashReportKeepsOnlyCrashIdentifiers() {
        let markerURL = tempMarker()
        CrashMarkerStore.write(CrashMarker(kind: .signal, name: "SIGTRAP", code: 5,
                                           appVersion: "2026.2", build: "40",
                                           image: image.uuid, screen: "/settings",
                                           frames: [0x1a2b4]), to: markerURL)
        let queue = EventQueue(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("umami-q-\(UUID().uuidString).json"), maxSize: 500)
        var config = Configuration(websiteId: "w", host: "app.ios",
                                   baseURL: URL(string: "https://x.test")!,
                                   flushInterval: 3600, maxQueueSize: 500, batchSize: 20)
        config.includeDeviceMetadata = false
        let client = UmamiClient(config: config, deviceInfo: device(), visitorId: VisitorID(),
                                 queue: queue, uploader: RecordingUploader(),
                                 defaults: UserDefaults(suiteName: "umami.detail.\(UUID().uuidString)")!,
                                 crashMarkerURL: markerURL)
        client.start()
        client.drainForTesting()

        let crash = queue.peekBatch(1)[0]
        XCTAssertEqual(crash.name, "error_app_crashed")
        XCTAssertNil(crash.url)
        XCTAssertEqual(crash.data["error_type"], .string("SIGTRAP"))
        XCTAssertNil(crash.data["app_version"])
        XCTAssertNil(crash.data["build"])
        XCTAssertNil(crash.data["last_screen"])
        XCTAssertNil(crash.data["crash_image"])
        XCTAssertNil(crash.data["crash_frames"])
    }
}
