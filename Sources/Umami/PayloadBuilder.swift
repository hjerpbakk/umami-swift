enum PayloadBuilder {
    static func build(event: Event, config: Configuration,
                      device: DeviceInfo, visitorId: String) -> UmamiPayload {
        var data: [String: AnalyticsValue] = [:]
        if config.includeDeviceMetadata {
            data = [
                "app_version": .string(device.appVersion),
                "build": .string(device.build),
                "os_version": .string(device.osVersion),
                "device_model": .string(device.deviceModel),
            ]
        }
        for (key, value) in event.data { data[key] = value } // caller overrides metadata

        // An offline crash may have been queued before the setting changed.
        let redactCrash = !config.includeDeviceMetadata && event.name == "error_app_crashed"
        if redactCrash {
            for key in ["app_version", "build", "last_screen", "crash_image", "crash_frames"] {
                data.removeValue(forKey: key)
            }
        }

        return UmamiPayload(payload: .init(
            website: config.websiteId,
            hostname: config.host,
            id: visitorId,
            name: event.name,
            title: event.title,
            url: redactCrash ? "/" : event.url ?? "/",
            language: config.includeDeviceMetadata ? device.locale : nil,
            screen: config.includeDeviceMetadata ? device.screen : nil,
            data: data))
    }

    /// A Safari-style user agent for the platform, with no app identity in it.
    /// Umami's bot filter (isbot) silently drops requests whose agent does not
    /// look like a browser, and it matches substrings, so a host like
    /// "bookscanner.ios" flags as a scanner bot. The app identifies itself in
    /// the payload (website id, hostname, app_version), never here.
    static func userAgent(device: DeviceInfo) -> String {
        let underscored = device.osVersion.replacingOccurrences(of: ".", with: "_")
        if device.osName == "macOS" {
            return "Mozilla/5.0 (Macintosh; Intel Mac OS X \(underscored)) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(device.osVersion) Safari/605.1.15"
        }
        let platform = device.deviceModel.hasPrefix("iPad")
            ? "iPad; CPU OS \(underscored)"
            : "iPhone; CPU iPhone OS \(underscored)"
        return "Mozilla/5.0 (\(platform) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(device.osVersion) Mobile/15E148 Safari/604.1"
    }

    static func userAgent(device: DeviceInfo, includeDeviceMetadata: Bool) -> String {
        guard includeDeviceMetadata else {
            return "Mozilla/5.0 (Macintosh; Intel Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        }
        return userAgent(device: device)
    }
}
