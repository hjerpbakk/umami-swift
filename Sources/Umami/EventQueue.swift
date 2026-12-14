import Foundation

/// A persisted, size-bounded FIFO queue of events.
///
/// - Important: `EventQueue` is NOT internally synchronized. It is not
///   thread-safe on its own; callers must serialize all access (a later
///   serial-queue-based client owns synchronization).
final class EventQueue {
    private var events: [Event] = []
    private let fileURL: URL
    private let maxSize: Int

    private let maximumAge: TimeInterval?
    private let now: () -> Date

    init(fileURL: URL, maxSize: Int, maximumAge: TimeInterval? = nil, now: @escaping () -> Date = Date.init) {
        self.maximumAge = maximumAge
        self.now = now
        self.fileURL = fileURL
        self.maxSize = max(0, maxSize)
        load()
        expire()
    }

    var count: Int {
        expire()
        return events.count
    }

    private func expire() {
        guard let maximumAge else { return }
        let date = now()
        let oldCount = events.count
        events.removeAll { event in
            guard let queuedAt = event.queuedAt else { return true }
            let age = date.timeIntervalSince(queuedAt)
            // Tolerate small backward clock corrections, not dates far in the future.
            return !maximumAge.isFinite || maximumAge <= 0 || age < -300 || age >= maximumAge
        }
        if events.count != oldCount { persist() }
    }

    func append(_ event: Event) {
        expire()
        if let maximumAge, !maximumAge.isFinite || maximumAge <= 0 { return }
        var queued = event
        queued.queuedAt = now()
        events.append(queued)
        enforceMaxSize()
        persist()
    }

    func peekBatch(_ n: Int) -> [Event] {
        expire()
        return Array(events.prefix(n))
    }

    /// Removes the given events by identity (not position), so events evicted
    /// from the front by `enforceMaxSize()` while a batch is in flight are not
    /// mistaken for delivered events.
    func remove(_ batch: [Event]) {
        let ids = Set(batch.map(\.id))
        events.removeAll { ids.contains($0.id) }
        persist()
    }

    private func persist() {
        do {
            let data = try JSONEncoder().encode(events)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Persistence is best-effort; never crash the host app.
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([Event].self, from: data) else { return }
        events = decoded
        enforceMaxSize()
    }

    private func enforceMaxSize() {
        if events.count > maxSize {
            events.removeFirst(events.count - maxSize)
        }
    }

    static func defaultFileURL() -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent("Umami", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("queue.json")
    }
}
