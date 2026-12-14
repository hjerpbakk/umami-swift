import Foundation

/// Last-resort handlers for uncaught exceptions and fatal signals. A crash
/// writes a `CrashMarker` that the next launch reports as an
/// `error_app_crashed` event. Reporting from a crashing process is
/// unreliable, so the marker-then-report-next-launch split is deliberate.
/// The previous exception handler is chained. Signal handlers replace any
/// earlier ones, and the signal is re-raised with the default handler so the
/// system crash reporter still runs.
enum CrashWatcher {
    nonisolated(unsafe) private static var markerURL: URL?
    nonisolated(unsafe) private static var previousExceptionHandler: (@convention(c) (NSException) -> Void)?
    nonisolated(unsafe) private static var installed = false

    nonisolated(unsafe) private static var appVersion: String?
    nonisolated(unsafe) private static var build: String?
    nonisolated(unsafe) private static var image: CrashImage?
    nonisolated(unsafe) private static var includeDeviceMetadata = true

    // Everything the signal handler touches is prepared up front, so the
    // handler itself only reads memory and calls open/write/close, which are
    // async-signal-safe.
    nonisolated(unsafe) private static var markerPath: [CChar] = []
    nonisolated(unsafe) private static var signalHeaders: [(sig: Int32, bytes: [UInt8])] = []
    nonisolated(unsafe) private static var screenPrefix: [UInt8] = []
    nonisolated(unsafe) private static var framesPrefix: [UInt8] = []
    static let screenCapacity = 128
    static let maxFrames = 8
    nonisolated(unsafe) private static let screenBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: screenCapacity)
    nonisolated(unsafe) private static var screenLength = 0
    nonisolated(unsafe) private static let frameBuffer = UnsafeMutablePointer<UInt>.allocate(capacity: maxFrames)
    nonisolated(unsafe) private static let hexBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 2 + 2 * MemoryLayout<UInt>.size)

    private static let fatalSignals: [Int32] = [SIGABRT, SIGILL, SIGSEGV, SIGFPE, SIGBUS, SIGTRAP]

    static func install(markerURL url: URL, device: DeviceInfo, includeDeviceMetadata: Bool = true) {
        guard !installed else { return }
        installed = true
        prepare(markerURL: url, device: device,
                image: includeDeviceMetadata ? CrashImage.containing(#dsohandle) : nil,
                includeDeviceMetadata: includeDeviceMetadata)
        previousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            CrashWatcher.uncaughtException(exception)
        }
        installSignalHandlers()
    }

    /// Sets the details every marker carries. Separate from `install` so tests
    /// can write markers without installing handlers.
    static func prepare(markerURL url: URL, device: DeviceInfo, image: CrashImage?,
                        includeDeviceMetadata: Bool = true) {
        markerURL = url
        self.includeDeviceMetadata = includeDeviceMetadata
        appVersion = includeDeviceMetadata ? device.appVersion : nil
        build = includeDeviceMetadata ? device.build : nil
        self.image = includeDeviceMetadata ? image : nil
        markerPath = Array(url.path.utf8CString)
        signalHeaders = fatalSignals.map { sig in
            (sig, Array(marker(kind: .signal, name: signalName(sig), code: Int(sig)).header.utf8))
        }
        screenPrefix = Array("\(CrashMarker.Key.screen)=".utf8)
        framesPrefix = Array("\(CrashMarker.Key.frames)=".utf8)
        _ = (screenBuffer, frameBuffer, hexBuffer, screenLength)
    }

    /// Remembers the screen the user is on, so a crash can name it. Not
    /// locked, since the signal handler can't take a lock: two threads
    /// changing screen at once can leave a mixed name, which only costs the hint.
    static func noteScreen(_ path: String) {
        let bytes = path.utf8.prefix(screenCapacity).map { $0 == UInt8(ascii: "\n") ? UInt8(ascii: "_") : $0 }
        screenLength = 0
        bytes.withUnsafeBufferPointer { screenBuffer.update(from: $0.baseAddress!, count: $0.count) }
        screenLength = bytes.count
    }

    private static func currentScreen() -> String? {
        let length = min(screenLength, screenCapacity)
        guard length > 0 else { return nil }
        return String(decoding: UnsafeBufferPointer(start: screenBuffer, count: length), as: UTF8.self)
    }

    private static func marker(kind: CrashMarker.Kind, name: String, code: Int) -> CrashMarker {
        CrashMarker(kind: kind, name: name, code: code, appVersion: appVersion,
                    build: build, image: image?.uuid)
    }

    // MARK: Exceptions

    private static func uncaughtException(_ exception: NSException) {
        if let url = markerURL {
            handleException(exception, markerURL: url)
        }
        previousExceptionHandler?(exception)
    }

    /// Writes the exception marker. Only the exception name is recorded;
    /// `reason` and `userInfo` can carry user content and are never read.
    static func handleException(_ exception: NSException, markerURL: URL,
                                returnAddresses: [UInt]? = nil) {
        let addresses = returnAddresses ?? exception.callStackReturnAddresses.map(\.uintValue)
        var crash = marker(kind: .exception, name: sanitized(exception.name.rawValue), code: 0)
        crash.screen = includeDeviceMetadata ? currentScreen() : nil
        if includeDeviceMetadata, let image {
            // Return addresses point past the call; minus one maps to the call itself.
            crash.frames = Array(addresses.filter { $0 > image.start && image.contains($0) }
                .prefix(maxFrames).map { $0 - image.start - 1 })
        }
        CrashMarkerStore.write(crash, to: markerURL)
    }

    // MARK: Signals

    /// None on watchOS: installing a signal handler there trapped inside
    /// libc's sigaction at launch (Apple Watch SE on watchOS 26.6.1), so the
    /// watch reports uncaught exceptions only.
    private static func installSignalHandlers() {
        #if !os(watchOS)
        for sig in fatalSignals {
            var action = sigaction()
            action.__sigaction_u.__sa_sigaction = { sig, _, context in
                CrashWatcher.fatalSignal(sig, context)
            }
            action.sa_flags = SA_SIGINFO
            sigemptyset(&action.sa_mask)
            sigaction(sig, &action, nil)
        }
        #endif
    }

    #if !os(watchOS)
    private static func fatalSignal(_ sig: Int32, _ context: UnsafeMutableRawPointer?) {
        let (pc, fp) = registers(context)
        let thread = pthread_self()
        let high = UInt(bitPattern: pthread_get_stackaddr_np(thread))
        let low = high &- UInt(pthread_get_stacksize_np(thread))
        writeSignalMarker(sig, pc: pc, fp: fp, stackLow: low, stackHigh: high)
        signal(sig, SIG_DFL)
        raise(sig)
    }

    private static func registers(_ context: UnsafeMutableRawPointer?) -> (pc: UInt, fp: UInt) {
        guard let mcontext = context?.assumingMemoryBound(to: ucontext_t.self).pointee.uc_mcontext else {
            return (0, 0)
        }
        #if arch(arm64)
        return (UInt(mcontext.pointee.__ss.__pc), UInt(mcontext.pointee.__ss.__fp))
        #elseif arch(x86_64)
        return (UInt(mcontext.pointee.__ss.__rip), UInt(mcontext.pointee.__ss.__rbp))
        #else
        return (0, 0)
        #endif
    }
    #endif

    /// Writes the signal marker from the crashing thread's pc and frame
    /// pointer. Never replaces a marker that is already there: an uncaught
    /// exception writes its own and then aborts, and its name says more than
    /// SIGABRT.
    static func writeSignalMarker(_ sig: Int32, pc: UInt, fp: UInt, stackLow: UInt, stackHigh: UInt) {
        var headerIndex = -1
        for i in 0..<signalHeaders.count where signalHeaders[i].sig == sig { headerIndex = i }
        guard headerIndex >= 0, markerPath.count > 1 else { return }
        let fd = markerPath.withUnsafeBufferPointer { open($0.baseAddress!, O_WRONLY | O_CREAT | O_EXCL, 0o644) }
        guard fd >= 0 else { return }
        defer { close(fd) }
        signalHeaders[headerIndex].bytes.withUnsafeBufferPointer { writeBytes(fd, $0) }
        let screen = includeDeviceMetadata ? min(screenLength, screenCapacity) : 0
        if screen > 0 {
            screenPrefix.withUnsafeBufferPointer { writeBytes(fd, $0) }
            writeBytes(fd, UnsafeBufferPointer(start: screenBuffer, count: screen))
            writeNewline(fd)
        }
        guard let image else { return }
        let count = walkFrames(pc: pc, fp: fp, stackLow: stackLow, stackHigh: stackHigh,
                               image: image, into: frameBuffer, capacity: maxFrames)
        guard count > 0 else { return }
        framesPrefix.withUnsafeBufferPointer { writeBytes(fd, $0) }
        for i in 0..<count {
            if i > 0 { writeByte(fd, UInt8(ascii: " ")) }
            writeHex(fd, frameBuffer[i])
        }
        writeNewline(fd)
    }

    /// Collects offsets into `image`: the pc itself, then the return address
    /// of each frame on the frame-pointer chain, minus one so it maps to the
    /// call. Only follows frame pointers that stay inside the thread's stack
    /// and move up it, so a broken chain ends the walk instead of faulting.
    static func walkFrames(pc: UInt, fp start: UInt, stackLow: UInt, stackHigh: UInt,
                           image: CrashImage, into out: UnsafeMutablePointer<UInt>,
                           capacity: Int) -> Int {
        var count = 0
        if image.contains(pc), count < capacity {
            out[count] = pc - image.start
            count += 1
        }
        let word = UInt(MemoryLayout<UInt>.size)
        var fp = start
        var hops = 0
        while count < capacity, hops < 64, fp >= stackLow, fp % word == 0,
              stackHigh >= 2 * word, fp <= stackHigh - 2 * word,
              let frame = UnsafePointer<UInt>(bitPattern: fp) {
            let next = frame[0]
            let ret = frame[1]
            if ret > image.start, image.contains(ret) {
                out[count] = ret - image.start - 1
                count += 1
            }
            guard next > fp else { break }
            fp = next
            hops += 1
        }
        return count
    }

    private static func writeBytes(_ fd: Int32, _ bytes: UnsafeBufferPointer<UInt8>) {
        if let base = bytes.baseAddress, !bytes.isEmpty { _ = write(fd, base, bytes.count) }
    }

    private static func writeByte(_ fd: Int32, _ byte: UInt8) {
        hexBuffer[0] = byte
        _ = write(fd, hexBuffer, 1)
    }

    private static func writeNewline(_ fd: Int32) { writeByte(fd, UInt8(ascii: "\n")) }

    /// `0x` and lowercase hex, matching `CrashMarker.format`.
    private static func writeHex(_ fd: Int32, _ value: UInt) {
        var length = 1
        var rest = value >> 4
        while rest > 0 { length += 1; rest >>= 4 }
        hexBuffer[0] = UInt8(ascii: "0")
        hexBuffer[1] = UInt8(ascii: "x")
        var v = value
        for i in stride(from: length - 1, through: 0, by: -1) {
            let nibble = UInt8(v & 0xf)
            hexBuffer[2 + i] = nibble < 10 ? UInt8(ascii: "0") + nibble : UInt8(ascii: "a") + nibble - 10
            v >>= 4
        }
        _ = write(fd, hexBuffer, 2 + length)
    }

    static func signalName(_ sig: Int32) -> String {
        switch sig {
        case SIGABRT: return "SIGABRT"
        case SIGILL: return "SIGILL"
        case SIGSEGV: return "SIGSEGV"
        case SIGFPE: return "SIGFPE"
        case SIGBUS: return "SIGBUS"
        case SIGTRAP: return "SIGTRAP"
        default: return "SIG\(sig)"
        }
    }

    /// Keeps the marker format parseable whatever the name is.
    private static func sanitized(_ name: String) -> String {
        name.replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\n", with: "_")
    }
}
