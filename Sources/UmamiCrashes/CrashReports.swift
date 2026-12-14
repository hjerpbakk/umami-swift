import Foundation

/// Local crash capture only. This product does not upload data or read preferences.
public enum CrashReports {
    /// Install once at launch, after permission. Supply a private file URL in
    /// an existing writable directory. Do not combine with another crash handler.
    /// Signal handlers remain installed until process exit.
    public static func install(at file: URL) {
        CrashWatcher.install(markerURL: file, version: nil, build: nil)
    }

    /// Read and remove a previous marker before installing handlers.
    public static func consume(at file: URL) -> CrashMarker? {
        CrashMarkerStore.consume(at: file)
    }
}
