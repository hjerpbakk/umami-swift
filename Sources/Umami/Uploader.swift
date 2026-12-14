import Foundation
import os

enum UploadResult: Equatable {
    case delivered, retry, rejected

    static func classify(_ status: Int) -> Self {
        switch status {
        case 200...299: return .delivered
        case 408, 425, 429, 500...599: return .retry
        case 400, 413, 422: return .rejected
        default: return .retry
        }
    }
}

protocol EventUploader {
    func send(_ payloads: [UmamiPayload], to baseURL: URL, userAgent: String,
              completion: @escaping (UploadResult) -> Void)
}

struct NetworkUploader: EventUploader {
    let session: URLSession
    private let log = Logger(subsystem: "com.hjerpbakk.umami", category: "uploader")

    func send(_ payloads: [UmamiPayload], to baseURL: URL, userAgent: String,
              completion: @escaping (UploadResult) -> Void) {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/batch"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        do {
            request.httpBody = try JSONEncoder().encode(payloads)
        } catch {
            log.debug("encode failed: \(String(describing: error), privacy: .public)")
            completion(.rejected)
            return
        }
        let task = session.dataTask(with: request) { _, response, error in
            if let error {
                self.log.debug("send failed: \(String(describing: error), privacy: .public)")
                completion(.retry)
                return
            }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            completion(.classify(code))
        }
        task.resume()
    }
}
