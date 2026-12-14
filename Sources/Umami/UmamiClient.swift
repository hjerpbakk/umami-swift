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
    private let visitorId: VisitorID
    private let queue: EventQueue
    private let uploader: EventUploader
    private let defaults: UserDefaults
    private let crashMarkerURL: URL?
    private let reportCrashes: Bool
    private let work = DispatchQueue(label: "com.hjerpbakk.umami")
    private let log = Logger(subsystem: "com.hjerpbakk.umami", category: "client")

    private var timer: DispatchSourceTimer?
    private var flushing = false
    private var consecutiveFailures = 0
    private var nextAttempt = Date.distantPast
    private var cancelUpload: (() -> Void)?

    /// Bumped by `withdrawConsent`. Events and upload results carry the value
    /// they started with and are dropped when it no longer matches.
    private let consentLock = NSLock()
    private var generation = 0
    private var currentGeneration: Int {
        consentLock.lock(); defer { consentLock.unlock() }
        return generation
    }

    /// Set while a withdrawal has not yet emptied the files on disk, so the
    /// next launch finishes it before anything can be sent.
    static let purgePendingKey = "umami.purgePending"

    // Test hooks (internal).
    var onUploadFinished: ((Bool) -> Void)?
    func drainForTesting() { work.sync {} }

    init(config: Configuration, deviceInfo: DeviceInfo, visitorId: VisitorID,
         queue: EventQueue, uploader: EventUploader, defaults: UserDefaults,
         crashMarkerURL: URL? = nil, reportCrashes: Bool = true) {
        self.config = config
        self.deviceInfo = deviceInfo
        self.visitorId = visitorId
        self.queue = queue
        self.uploader = uploader
        self.defaults = defaults
        self.crashMarkerURL = crashMarkerURL
        self.reportCrashes = reportCrashes
        if defaults.bool(forKey: Self.purgePendingKey) {
            purgeStored()
            if defaults.bool(forKey: Self.purgePendingKey) { EnabledFlag.set(false, defaults) }
        }
    }

    var isEnabled: Bool { EnabledFlag.get(defaults) && !defaults.bool(forKey: Self.purgePendingKey) }

    func setEnabled(_ enabled: Bool) {
        if enabled && defaults.bool(forKey: Self.purgePendingKey) {
            work.sync { purgeStored() }
            guard !defaults.bool(forKey: Self.purgePendingKey) else { return }
        }
        EnabledFlag.set(enabled, defaults)
        CrashWatcher.paused = !enabled
    }

    /// Turns analytics off and erases what it holds: queued events, a crash
    /// marker and the last screen. Cancels an upload in flight, ignores its
    /// result and resets the backoff. Rotates the visitor id, so a later
    /// opt-in starts as a new visitor. Returns when all of this is done.
    /// Must not be called on the client's work queue.
    func withdrawConsent() {
        consentLock.lock()
        EnabledFlag.set(false, defaults)
        generation += 1
        consentLock.unlock()
        CrashWatcher.paused = true
        defaults.set(true, forKey: Self.purgePendingKey)
        work.sync {
            cancelUpload?()
            cancelUpload = nil
            flushing = false
            consecutiveFailures = 0
            nextAttempt = .distantPast
            visitorId.rotate()
            CrashWatcher.noteScreen("")
            purgeStored()
        }
    }

    /// Empties the queue and deletes the crash marker. Clears the pending flag
    /// only when both are gone from disk.
    private func purgeStored() {
        var purged = queue.removeAll()
        if let crashMarkerURL {
            purged = EventQueue.erase(crashMarkerURL) && purged
        }
        if purged { defaults.removeObject(forKey: Self.purgePendingKey) }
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
        guard reportCrashes, !defaults.bool(forKey: Self.purgePendingKey), let crashMarkerURL,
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
        // Checked together, so an event that races a withdrawal is either
        // refused here or dropped below once the generation has moved on.
        consentLock.lock()
        let started = generation
        let enabled = isEnabled
        consentLock.unlock()
        guard enabled else { return }
        let event = makeEvent()
        work.async {
            guard started == self.currentGeneration else { return }
            if let screen { CrashWatcher.noteScreen(screen) }
            self.queue.append(event)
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
        let started = currentGeneration
        guard isEnabled, !flushing, queue.count > 0, Date() >= nextAttempt else { return }
        let batch = queue.peekBatch(config.batchSize)
        guard !batch.isEmpty else { return }
        let visitor = visitorId.current()
        let payloads = batch.map {
            PayloadBuilder.build(event: $0, config: config, device: deviceInfo, visitorId: visitor)
        }
        let userAgent = PayloadBuilder.userAgent(device: deviceInfo)
        // Commit the upload under the same lock as withdrawal. An upload
        // either starts before withdrawal or never starts.
        consentLock.lock(); defer { consentLock.unlock() }
        guard started == generation, isEnabled else { return }
        flushing = true
        cancelUpload = uploader.send(payloads, to: config.baseURL, userAgent: userAgent) { [weak self] success in
            guard let self else { return }
            self.work.async {
                // A withdrawal already reset this state; the batch is gone.
                guard started == self.currentGeneration else { return }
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
