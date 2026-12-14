import Foundation
import UmamiCrashes

extension CrashMarkerStore {
    static func defaultFileURL() -> URL {
        EventQueue.defaultFileURL().deletingLastPathComponent()
            .appendingPathComponent("crash-marker")
    }
}
