import Foundation
import SaidDoneCore

/// HTTP plumbing shared by the cloud engines: sessions, retries, and mapping failures to `EngineError`.
enum HTTP {
    enum Outcome: Sendable {
        case success(Data, HTTPURLResponse)
        case rejected(status: Int, body: Data, error: EngineError)
    }

    enum Attempt<T: Sendable>: Sendable {
        case done(T)
        case retry(EngineError)
    }

    static func configuration(proxy: Proxy?) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 4
        if let proxy {
            configuration.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: 1,
                kCFNetworkProxiesHTTPProxy as String: proxy.host,
                kCFNetworkProxiesHTTPPort as String: proxy.port,
                kCFNetworkProxiesHTTPSEnable as String: 1,
                kCFNetworkProxiesHTTPSProxy as String: proxy.host,
                kCFNetworkProxiesHTTPSPort as String: proxy.port,
            ]
        }
        return configuration
    }

    static func session(proxy: Proxy?) -> URLSession {
        URLSession(configuration: configuration(proxy: proxy))
    }

    static func downloadSession(proxy: Proxy?) -> URLSession {
        let configuration = configuration(proxy: proxy)
        configuration.timeoutIntervalForResource = 60 * 60
        return URLSession(configuration: configuration)
    }

    static func send(_ request: URLRequest, on session: URLSession) async throws(EngineError) -> (Data, HTTPURLResponse) {
        switch try await perform(request, on: session) {
        case let .success(data, response): return (data, response)
        case let .rejected(_, _, error): throw error
        }
    }

    /// Single non-retrying probe (for lightweight connection prewarm where retries would waste sockets/time).
    static func performOnce(_ request: URLRequest, on session: URLSession) async throws(EngineError) -> Outcome {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw EngineError.badResponse }
            if (200..<300).contains(http.statusCode) { return .success(data, http) }
            let failure = error(status: http.statusCode, body: data)
            if case .rejected = failure {
                return .rejected(status: http.statusCode, body: data, error: failure)
            }
            throw failure
        } catch let error as URLError {
            throw Self.error(error)
        } catch let error as EngineError {
            throw error
        } catch {
            throw Task.isCancelled ? .cancelled : .badResponse
        }
    }

    static func perform(_ request: URLRequest, on session: URLSession) async throws(EngineError) -> Outcome {
        try await withRetry {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw EngineError.badResponse }
            if (200..<300).contains(http.statusCode) { return .done(.success(data, http)) }
            return try failureAttempt(status: http.statusCode, body: data) {
                .rejected(status: $0, body: $1, error: $2)
            }
        }
    }

    static func withRetry<T: Sendable>(
        canRetry: () -> Bool = { true },
        operation: () async throws -> Attempt<T>
    ) async throws(EngineError) -> T {
        var attempt = 0
        while true {
            let failure: EngineError
            let retryable: Bool
            do {
                switch try await operation() {
                case let .done(value):
                    return value
                case let .retry(error):
                    failure = error
                    retryable = canRetry() && error.isTransient
                }
            } catch let error as URLError {
                failure = Self.error(error)
                retryable = canRetry() && Self.isRetryable(error)
            } catch let error as EngineError {
                throw error
            } catch is CancellationError {
                throw .cancelled
            } catch {
                throw Task.isCancelled ? .cancelled : .badResponse
            }
            guard attempt < 2, retryable, !Task.isCancelled else { throw failure }
            attempt += 1
            do { try await Task.sleep(for: .milliseconds(400 * attempt * attempt)) } catch { throw .cancelled }
        }
    }

    static func failureAttempt<T: Sendable>(
        status: Int,
        body: Data,
        rejected: (Int, Data, EngineError) -> T
    ) throws(EngineError) -> Attempt<T> {
        let failure = error(status: status, body: body)
        if failure.isTransient { return .retry(failure) }
        if case .rejected = failure { return .done(rejected(status, body, failure)) }
        throw failure
    }

    static func readData(from bytes: URLSession.AsyncBytes, limit: Int? = nil) async throws -> Data {
        var data = Data()
        for try await byte in bytes {
            if let limit, data.count >= limit { break }
            data.append(byte)
        }
        return data
    }

    static func error(status: Int, body: Data) -> EngineError {
        switch status {
        case 401, 403: .unauthorized
        case 408: .timedOut
        case 429:
            isQuotaExhausted(in: body)
                ? .rejected(message(in: body) ?? "HTTP 429")
                : .rateLimited
        case 500...599: .serverBusy
        default: .rejected(message(in: body) ?? "HTTP \(status)")
        }
    }

    static func isQuotaExhausted(in body: Data) -> Bool {
        guard !body.isEmpty else { return false }
        let raw = String(decoding: body.prefix(2048), as: UTF8.self).lowercased()
        let decoded = message(in: body)?.lowercased() ?? ""
        let markers = [
            "insufficient_quota",
            "credit_balance_exhausted",
            "quota_exceeded",
            "insufficient_balance",
            "insufficient balance",
            "billing_hard_limit_reached",
            "exceeded your current quota",
            "out of credits",
            "no credits remaining",
            "credit balance is too low",
            "credit balance exhausted",
            "余额不足",
        ]
        return markers.contains { raw.contains($0) || decoded.contains($0) }
    }

    static func error(_ error: URLError) -> EngineError {
        switch error.code {
        case .cancelled: .cancelled
        case .timedOut: .timedOut
        default: .offline
        }
    }

    static func isRetryable(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut, .networkConnectionLost:
            true
        default:
            false
        }
    }

    /// The human-readable part of an error body: OpenAI's `{"error": {"message"}}` and its common variants.
    static func message(in body: Data) -> String? {
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        let candidates: [Any?] = [
            (json?["error"] as? [String: Any])?["message"], json?["error"], json?["message"], json?["detail"],
        ]
        if let message = candidates.lazy.compactMap({ $0 as? String }).first(where: { !$0.isEmpty }) {
            return message
        }
        let text = String(decoding: body.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

extension EngineError {
    /// Worth retrying after a short wait.
    var isTransient: Bool {
        switch self {
        case .timedOut, .rateLimited, .serverBusy: true
        default: false
        }
    }
}
