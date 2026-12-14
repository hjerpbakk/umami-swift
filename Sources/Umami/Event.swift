import Foundation

/// A named custom event, or a pageview when `name` is nil.
struct Event: Codable, Equatable {
    // A caller-supplied id belongs only to this in-memory event.
    var visitorID: String? = nil
    private enum CodingKeys: String, CodingKey {
        case id, name, url, title, data
    }

    var id: UUID = UUID()
    let name: String?
    var url: String? = nil
    var title: String? = nil
    let data: [String: AnalyticsValue]
}
