import Foundation

/// A host decision. Use independent random UUIDs for different purposes.
public enum Consent: Equatable, Sendable {
    case denied
    case usage
    case installation(UUID)
    case account(UUID)
}

/// Values must match the event's schema. No arbitrary strings.
public enum Field: Sendable {
    case flag
    case count(ClosedRange<Int>)
    case choice(Set<String>)

    func accepts(_ value: Value) -> Bool {
        switch (self, value) {
        case (.flag, .flag): return true
        case let (.count(range), .count(n)): return range.contains(n)
        case let (.choice(options), .choice(s)): return options.contains(s)
        default: return false
        }
    }
}

public enum Value: Encodable, Sendable, Equatable {
    case flag(Bool)
    case count(Int)
    case choice(String)

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .flag(let value): try container.encode(value)
        case .count(let value): try container.encode(value)
        case .choice(let value): try container.encode(value)
        }
    }
}

public struct Configuration: Sendable {
    public enum Delivery: Sendable, Equatable {
        case inspect
        /// Only permits network delivery outside debug builds.
        case production
        /// Explicit development endpoint. Only literal loopback is accepted.
        case loopback
    }

    public enum AutomaticEvent: Sendable { case launch, foreground }
    public let websiteID: UUID
    public let hostname: String
    public let baseURL: URL
    public var consent: Consent = .denied
    public var delivery: Delivery = .inspect
    public var events: [String: [String: Field]] = [:]
    public var screens: Set<String> = []
    public var automaticEvents: Set<AutomaticEvent> = []
    /// Static, host-approved fields. Never populated by device inspection.
    public var metadata: [String: Value] = [:]
    public var capacity = 100
    public var maximumAge: TimeInterval = 3600

    public init(websiteID: UUID, hostname: String, baseURL: URL) {
        self.websiteID = websiteID
        self.hostname = hostname
        self.baseURL = baseURL
    }

    var permitsUpload: Bool {
        guard let host = baseURL.host, !host.isEmpty, baseURL.user == nil,
              baseURL.password == nil, baseURL.query == nil, baseURL.fragment == nil else { return false }
        switch delivery {
        case .inspect: return false
        case .loopback: return host == "127.0.0.1" && baseURL.scheme == "http"
        case .production:
            #if DEBUG
            return false
            #else
            return baseURL.scheme == "https"
            #endif
        }
    }
}
