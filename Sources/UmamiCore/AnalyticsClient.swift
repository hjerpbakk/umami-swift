import Foundation
#if os(watchOS)
import WatchKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Independent memory-only analytics. All mutable state belongs to this serial queue.
public final class AnalyticsClient: @unchecked Sendable {
    private struct Envelope: Encodable {
        let type = "event"
        let payload: Payload
    }

    private struct Payload: Encodable {
        let website: String
        let hostname: String
        let id: String
        let name: String?
        let url: String
        let data: [String: Value]
    }

    private struct Pending {
        let body: Data
        let deadline: Date
    }

    private let config: Configuration
    private let work = DispatchQueue(label: "umami.core")
    private let now: @Sendable () -> Date
    private let session: URLSession
    private var consent = Consent.denied
    private var visitor: UUID?
    private var path = "/"
    private var pending: [Pending] = []
    private var timer: DispatchSourceTimer?
    private var observer: NSObjectProtocol?
    private var task: URLSessionDataTask?
    private var generation = 0
    private var failures = 0
    private var nextAttempt = Date.distantPast

    public convenience init(_ configuration: Configuration) {
        self.init(configuration, session: Transport.session(), now: { Date() })
    }

    init(_ configuration: Configuration, session: URLSession, now: @escaping @Sendable () -> Date) {
        var policy = configuration
        policy.consent = .denied // Do not retain an initial account id after sign-out.
        self.config = policy
        self.session = session
        self.now = now
        updateConsent(configuration.consent)
        if configuration.automaticEvents.contains(.launch) { launch() }
        observeForeground()
    }

    deinit {
        timer?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        session.invalidateAndCancel()
    }

    /// Discard pending events and screen context on every change.
    /// Already transmitted data cannot be recalled.
    public func updateConsent(_ decision: Consent) {
        work.sync {
            guard decision != consent else { return }
            generation += 1
            timer?.cancel()
            timer = nil
            task?.cancel()
            task = nil
            pending.removeAll()
            failures = 0
            nextAttempt = .distantPast
            path = "/"
            consent = decision
            switch decision {
            case .denied: visitor = nil
            case .usage: visitor = UUID()
            case .installation(let id), .account(let id): visitor = id
            }
            if visitor != nil {
                let timer = DispatchSource.makeTimerSource(queue: work)
                timer.schedule(deadline: .now() + 15, repeating: 15)
                timer.setEventHandler { [weak self] in self?.sendNext() }
                timer.resume()
                self.timer = timer
            }
        }
    }

    @discardableResult
    public func track(_ name: String, _ fields: [String: Value] = [:]) -> Bool {
        work.sync {
            guard visitor != nil, let rules = config.events[name],
                  fields.allSatisfy({ rules[$0.key]?.accepts($0.value) == true }) else { return false }
            return append(name, fields)
        }
    }

    @discardableResult
    public func screen(_ screen: String) -> Bool {
        work.sync {
            guard visitor != nil, config.screens.contains(screen) else { return false }
            path = screen.hasPrefix("/") ? screen : "/" + screen
            return append(nil, [:])
        }
    }

    /// Local inspection only. The returned JSON includes the current visitor ID.
    public func preview() -> [Data] {
        work.sync {
            expire()
            return config.delivery == .inspect ? pending.map(\.body) : []
        }
    }

    public func flush() { work.sync { sendNext() } }

    private func append(_ name: String?, _ fields: [String: Value]) -> Bool {
        guard let visitor, config.capacity > 0, config.maximumAge.isFinite, config.maximumAge > 0 else { return false }
        let payload = Payload(website: config.websiteID.uuidString.lowercased(), hostname: config.hostname,
                              id: visitor.uuidString.lowercased(), name: name, url: path,
                              data: config.metadata.merging(fields) { fixed, _ in fixed })
        guard let body = try? JSONEncoder().encode(Envelope(payload: payload)) else { return false }
        expire()
        if pending.count >= config.capacity { pending.removeFirst() }
        pending.append(Pending(body: body, deadline: now().addingTimeInterval(config.maximumAge)))
        return true
    }

    private func expire() {
        let date = now()
        pending.removeAll { $0.deadline <= date }
    }

    private func sendNext() {
        expire()
        guard visitor != nil, config.permitsUpload, task == nil, !pending.isEmpty,
              now() >= nextAttempt else { return }
        let item = pending.removeFirst()
        let started = generation
        let request = Transport.request(item.body, baseURL: config.baseURL)
        task = session.dataTask(with: request) { [weak self] _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode
            let retry = Transport.shouldRetry(status: status, failed: error != nil)
            self?.work.async { [weak self] in
                guard let self, self.generation == started else { return }
                self.task = nil
                if retry {
                    if item.deadline > self.now(), self.pending.count < self.config.capacity {
                        self.pending.insert(item, at: 0)
                    }
                    self.failures = min(9, self.failures + 1)
                    self.nextAttempt = self.now().addingTimeInterval(min(300, pow(2, Double(self.failures))))
                    return
                }
                self.failures = 0
                self.nextAttempt = .distantPast
                self.sendNext()
            }
        }
        task?.resume()
    }

    private func launch() {
        work.sync {
            guard visitor != nil else { return }
            if config.screens.contains("/") {
                path = "/"
                _ = append(nil, [:])
            }
            if config.events["app_started"] != nil { _ = append("app_started", [:]) }
        }
    }

    private func observeForeground() {
        guard config.automaticEvents.contains(.foreground) else { return }
        #if os(watchOS)
        let notification = WKApplication.willEnterForegroundNotification
        #elseif canImport(UIKit)
        let notification = UIApplication.willEnterForegroundNotification
        #endif
        #if os(watchOS) || canImport(UIKit)
        observer = NotificationCenter.default.addObserver(forName: notification, object: nil, queue: nil) {
            [weak self] _ in self?.launch()
        }
        #endif
    }
}
