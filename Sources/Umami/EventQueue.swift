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

    init(fileURL: URL, maxSize: Int) {
        self.fileURL = fileURL
        self.maxSize = maxSize
        load()
    }

    var count: Int { events.count }

    func append(_ event: Event) {
        events.append(event)
        enforceMaxSize()
        persist()
    }

    func peekBatch(_ n: Int) -> [Event] {
        guard let first = events.first else { return [] }
        return Array(events.prefix(n).prefix { $0.visitorID == first.visitorID })
    }

    /// Removes the given events by identity (not position), so events evicted
    /// from the front by `enforceMaxSize()` while a batch is in flight are not
    /// mistaken for delivered events.
    func remove(_ batch: [Event]) {
        let ids = Set(batch.map(\.id))
        events.removeAll { ids.contains($0.id) }
        persist()
    }

    func resetVisitor(defaults: UserDefaults) {
        defaults.set(true, forKey: UmamiClient.resetPending)
        events.removeAll()
        if unlink(fileURL.path) == 0 || errno == ENOENT {
            defaults.removeObject(forKey: UmamiClient.resetPending)
        }
    }

    private func persist() {
        do {
            let data = try JSONEncoder().encode(events.filter { $0.visitorID == nil })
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
