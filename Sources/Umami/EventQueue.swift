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
        Array(events.prefix(n))
    }

    /// Removes the given events by identity (not position), so events evicted
    /// from the front by `enforceMaxSize()` while a batch is in flight are not
    /// mistaken for delivered events.
    func remove(_ batch: [Event]) {
        let ids = Set(batch.map(\.id))
        events.removeAll { ids.contains($0.id) }
        persist()
    }

    /// Drops every event in memory and on disk. Returns `false` when the file
    /// still holds the old events, so the caller can retry on the next launch.
    @discardableResult
    func removeAll() -> Bool {
        events.removeAll()
        return Self.erase(fileURL) || persist()
    }

    /// Missing is safe. Treat an inaccessible file as still pending.
    static func erase(_ url: URL) -> Bool {
        unlink(url.path) == 0 || errno == ENOENT
    }

    @discardableResult
    private func persist() -> Bool {
        do {
            let data = try JSONEncoder().encode(events)
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            // Persistence is best-effort; never crash the host app.
            return false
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

    static func defaultFileURL(createDirectory: Bool = true) -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent("Umami", isDirectory: true)
        if createDirectory { try? fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        return dir.appendingPathComponent("queue.json")
    }
}
