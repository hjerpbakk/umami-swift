import Foundation

/// No host cookies, cache, credentials or automatic redirects.
final class Transport: NSObject, URLSessionTaskDelegate {
    static func session(configuration: URLSessionConfiguration = .ephemeral) -> URLSession {
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: Transport(), delegateQueue: nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func request(_ body: Data, baseURL: URL) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/send"))
        request.httpMethod = "POST"
        request.httpBody = body
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("*", forHTTPHeaderField: "Accept-Language")
        // Umami ignores bot-like agents even on a successful HTTP response.
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        return request
    }

    static func shouldRetry(status: Int?, failed: Bool) -> Bool {
        guard !failed, let status else { return true }
        return !(200...399).contains(status) && ![400, 413, 422].contains(status)
    }
}
