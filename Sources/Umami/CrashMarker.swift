import Foundation

/// What crashed, reduced to identifiers that are safe to send: the exception
/// or signal name and number, the version and build that crashed, the last
/// screen name, and code offsets inside the app binary with that binary's
/// UUID. Never the reason, message, or anything the user typed.
struct CrashMarker: Equatable {
    enum Kind: String { case exception, signal }
    let kind: Kind
    let name: String
    let code: Int
    var appVersion: String? = nil
    var build: String? = nil
    var image: String? = nil
    var screen: String? = nil
    /// Offsets from the start of the app binary, crashing frame first.
    var frames: [UInt] = []

    /// The marker file: `kind:name:code` on the first line, then one
    /// `key=value` line per detail. The signal handler writes the same format
    /// by hand, appending the screen and frames lines to `header`.
    var serialized: String {
        var text = header
        if let screen { text += "\(Key.screen)=\(screen)\n" }
        if !frames.isEmpty { text += "\(Key.frames)=\(Self.format(frames))\n" }
        return text
    }

    /// Everything up to the screen and frames, which are only known at crash time.
    var header: String {
        var text = "\(kind.rawValue):\(name):\(code)\n"
        if let appVersion { text += "\(Key.version)=\(appVersion)\n" }
        if let build { text += "\(Key.build)=\(build)\n" }
        if let image { text += "\(Key.image)=\(image)\n" }
        return text
    }

    enum Key {
        static let version = "version"
        static let build = "build"
        static let image = "image"
        static let screen = "screen"
        static let frames = "frames"
    }

    static func format(_ frames: [UInt]) -> String {
        frames.map { "0x" + String($0, radix: 16) }.joined(separator: " ")
    }

    init(kind: Kind, name: String, code: Int, appVersion: String? = nil,
         build: String? = nil, image: String? = nil, screen: String? = nil,
         frames: [UInt] = []) {
        self.kind = kind
        self.name = name
        self.code = code
        self.appVersion = appVersion
        self.build = build
        self.image = image
        self.screen = screen
        self.frames = frames
    }

    init?(parsing raw: String) {
        let lines = raw.split(separator: "\n").map(String.init)
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3,
              let kind = Kind(rawValue: parts[0]),
              let code = Int(parts[2]) else { return nil }
        self.init(kind: kind, name: parts[1], code: code)
        for line in lines.dropFirst() {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let value = String(line[line.index(after: eq)...])
            switch line[..<eq] {
            case Key.version: appVersion = value
            case Key.build: build = value
            case Key.image: image = value
            case Key.screen: screen = value.isEmpty ? nil : value
            case Key.frames:
                frames = value.split(separator: " ").compactMap {
                    UInt($0.hasPrefix("0x") ? $0.dropFirst(2) : $0, radix: 16)
                }
            default: continue
            }
        }
    }
}

/// Persists a `CrashMarker` as a small text file next to the event queue,
/// written at crash time and consumed on the next launch.
enum CrashMarkerStore {
    static func defaultFileURL(createDirectory: Bool = true) -> URL {
        EventQueue.defaultFileURL(createDirectory: createDirectory).deletingLastPathComponent()
            .appendingPathComponent("crash-marker")
    }

    static func write(_ marker: CrashMarker, to url: URL) {
        if let data = marker.serialized.data(using: .utf8) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Reads and deletes the marker, so a crash is reported exactly once.
    static func consume(at url: URL) -> CrashMarker? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(at: url)
        return CrashMarker(parsing: raw)
    }
}
