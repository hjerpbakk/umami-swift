import Foundation
import os
#if os(watchOS)
import WatchKit
#elseif canImport(UIKit)
import UIKit
#endif

final class UmamiClient {
    private let config: Configuration
    private let deviceInfo: DeviceInfo
    private var visitorId: VisitorID
    private var suppliedID: String?
    private var cancelUpload: (() -> Void)?
    private let visitorLock = NSLock()
    private var generation = 0

    private var currentGeneration: Int {
        visitorLock.lock(); defer { visitorLock.unlock() }
        return generation
    }
    private let queue: EventQueue
    private let uploader: EventUploader
    private let defaults: UserDefaults
    private let crashMarkerURL: URL?
    private let work = DispatchQueue(label: "com.hjerpbakk.umami")
    private let log = Logger(subsystem: "com.hjerpbakk.umami", category: "client")

    private var timer: DispatchSourceTimer?
    private var flushing = false
    private var consecutiveFailures = 0
    private var nextAttempt = Date.distantPast

    // Test hooks (internal).
    var onUploadFinished: ((Bool) -> Void)?
    func drainForTesting() { work.sync {} }

    init(config: Configuration, deviceInfo: DeviceInfo, visitorId: VisitorID,
         queue: EventQueue, uploader: EventUploader, defaults: UserDefaults,
         crashMarkerURL: URL? = nil) {
        self.config = config
        self.deviceInfo = deviceInfo
        self.visitorId = visitorId
        self.queue = queue
        self.uploader = uploader
        self.defaults = defaults
        self.crashMarkerURL = crashMarkerURL
        if defaults.bool(forKey: Self.resetPending) { queue.resetVisitor(defaults: defaults) }
    }

    static let resetPending = "umami.visitorResetPending"

    var isEnabled: Bool { EnabledFlag.get(defaults) }

    func setEnabled(_ enabled: Bool) { EnabledFlag.set(enabled, defaults) }

    /// Serialized with enqueue and flush. Never carry offline activity
    /// across an account boundary, even when signing out while paused.
    func setVisitorID(_ id: String?) {
        work.sync {
            let next = (isEnabled ? id : nil).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            if let next, next == suppliedID { return }
            visitorLock.lock()
            generation += 1
            visitorLock.unlock()
            // The first assignment leaves earlier events on their original
            // temporary visitor. Sign-out and account switches end the session.
            if suppliedID != nil || next == nil {
                cancelUpload?()
                cancelUpload = nil
                queue.resetVisitor(defaults: defaults)
                flushing = false
                visitorId = VisitorID()
                nextAttempt = .distantPast
                consecutiveFailures = 0
            }
            suppliedID = next
            CrashWatcher.noteScreen("")
        }
    }

    func start() {
        startTimer()
        observeLifecycle()
        reportPendingCrash()
        screen("/")
        track("app_started")
    }

    /// Reports a crash from the previous run, left behind as a marker by
    /// `CrashWatcher`, then deletes the marker so it is reported once. A
    /// disabled client deletes it too, since a marker left on disk keeps the
    /// next crash from writing its own.
    private func reportPendingCrash() {
        guard let crashMarkerURL,
              let marker = CrashMarkerStore.consume(at: crashMarkerURL),
              isEnabled else { return }
        var data: [String: AnalyticsValue] = [
            "error_type": .string(marker.name),
            "error_domain": .string(marker.kind.rawValue),
            "error_code": .int(marker.code)
        ]
        // The version that crashed, not the one running now after an update.
        if let version = marker.appVersion { data["app_version"] = .string(version) }
        if let build = marker.build { data["build"] = .string(build) }
        if let screen = marker.screen { data["last_screen"] = .string(screen) }
        if let image = marker.image { data["crash_image"] = .string(image) }
        if !marker.frames.isEmpty { data["crash_frames"] = .string(CrashMarker.format(marker.frames)) }
        enqueue(Event(name: "error_app_crashed", url: marker.screen, data: data))
    }

    func track(_ name: String, _ data: [String: AnalyticsValue] = [:]) {
        enqueue(Event(name: name, data: data))
    }

    /// Reports a handled error as a custom event named `error_<name>`,
    /// carrying only the error's type, domain, and code.
    func error(_ name: String, _ error: (any Error)? = nil) {
        let prefixed = name.hasPrefix("error_") ? name : "error_" + name
        enqueue(Event(name: prefixed, data: ErrorMetadata.data(for: error)))
    }

    /// Records a screen view as a pageview (a payload without an event name),
    /// which is what the dashboard's Overview tab counts.
    func screen(_ name: String, _ data: [String: AnalyticsValue] = [:]) {
        let path = name.hasPrefix("/") ? name : "/" + name
        let title = path == "/" ? nil : String(path.dropFirst())
        enqueue(Event(name: nil, url: path, title: title, data: data), screen: path)
    }

    private func enqueue(_ makeEvent: @autoclosure () -> Event, screen: String? = nil) {
        let started = currentGeneration
        guard isEnabled else { return }
        // Converting an error to NSError can call back into the app.
        let event = makeEvent()
        work.async {
            guard started == self.currentGeneration else { return }
            if let screen { CrashWatcher.noteScreen(screen) }
            var queued = event
            queued.visitorID = self.suppliedID
            self.queue.append(queued)
            if self.queue.count >= self.config.batchSize {
                self.flushLocked()
            }
        }
    }

    func flush() {
        work.async { self.flushLocked() }
    }

    // Must be called on `work`.
    private func flushLocked() {
        guard isEnabled, !flushing, queue.count > 0, Date() >= nextAttempt else { return }
        let batch = queue.peekBatch(config.batchSize)
        guard !batch.isEmpty else { return }
        let session = visitorId
        let visitor = session.current()
        let payloads = batch.map {
            PayloadBuilder.build(event: $0, config: config, device: deviceInfo, visitorId: $0.visitorID ?? visitor)
        }
        let userAgent = PayloadBuilder.userAgent(device: deviceInfo)
        flushing = true
        cancelUpload = uploader.send(payloads, to: config.baseURL, userAgent: userAgent) { [weak self] success in
            guard let self else { return }
            self.work.async {
                // A late response cannot throttle or finish the next session.
                guard session === self.visitorId else { return }
                self.cancelUpload = nil
                self.flushing = false
                if success {
                    self.queue.remove(batch)
                    self.consecutiveFailures = 0
                    self.nextAttempt = .distantPast
                    self.onUploadFinished?(true)
                    if self.queue.count > 0 { self.flushLocked() }
                } else {
                    self.consecutiveFailures += 1
                    self.nextAttempt = Date().addingTimeInterval(
                        Backoff.delay(failures: self.consecutiveFailures))
                    self.log.debug("umami: batch upload failed, will retry (\(self.consecutiveFailures) consecutive failures)")
                    self.onUploadFinished?(false)
                }
            }
        }
    }

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: work)
        t.schedule(deadline: .now() + config.flushInterval, repeating: config.flushInterval)
        t.setEventHandler { [weak self] in self?.flushLocked() }
        t.resume()
        timer = t
    }

    private func observeLifecycle() {
        #if os(watchOS)
        let nc = NotificationCenter.default
        nc.addObserver(forName: WKApplication.didEnterBackgroundNotification,
                       object: nil, queue: nil) { [weak self] _ in self?.flush() }
        nc.addObserver(forName: WKApplication.willEnterForegroundNotification,
                       object: nil, queue: nil) { [weak self] _ in
            self?.screen("/")
            self?.track("app_started")
        }
        #elseif canImport(UIKit)
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                       object: nil, queue: nil) { [weak self] _ in self?.flush() }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification,
                       object: nil, queue: nil) { [weak self] _ in
            self?.screen("/")
            self?.track("app_started")
        }
        #endif
    }
}
