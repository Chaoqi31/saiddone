import Foundation
import SaidDoneCore

/// Incremental parser for OpenAI-compatible Server-Sent Events (`text/event-stream`).
struct SSEParser: Sendable {
    enum Event: Equatable, Sendable {
        case delta(String)
        case done
        case ignore
    }

    private(set) var isDone = false
    private(set) var sawDataEvent = false

    mutating func parseLine(_ rawLine: String) -> Event {
        guard !isDone else { return .done }
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        if line.isEmpty || line.hasPrefix(":") { return .ignore }
        guard line.hasPrefix("data:") else { return .ignore }

        var payload = line.dropFirst(5)
        if payload.first == " " { payload = payload.dropFirst() }
        let trimmed = payload.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return .ignore }
        if trimmed == "[DONE]" {
            isDone = true
            sawDataEvent = true
            return .done
        }

        guard let data = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]]
        else {
            return .ignore
        }
        sawDataEvent = true
        guard let delta = choices.first?["delta"] as? [String: Any],
              let content = delta["content"] as? String,
              !content.isEmpty
        else {
            return .ignore
        }
        return .delta(content)
    }
}

/// One client for every OpenAI-compatible endpoint: `/chat/completions`, `/audio/transcriptions` and `/models`.
struct OpenAICompatible: Sendable {
    let baseURL: URL
    let key: String
    let session: URLSession

    enum ChatOutcome: Sendable {
        case success(String)
        case rejected(status: Int, body: Data, error: EngineError)
    }

    /// `dialect` nil sends only the model and the messages, which any compatible server accepts.
    func chat(model: String, _ prompt: Prompt, dialect: ChatDialect?,
              includeReasoningSwitch: Bool = true) async throws(EngineError) -> String {
        switch try await chatOutcome(model: model, prompt, dialect: dialect,
                                     includeReasoningSwitch: includeReasoningSwitch) {
        case let .success(text): return text
        case let .rejected(_, _, error): throw error
        }
    }

    func chatOutcome(model: String, _ prompt: Prompt, dialect: ChatDialect?,
                     includeReasoningSwitch: Bool = true) async throws(EngineError) -> ChatOutcome {
        let request = chatRequest(model: model, prompt, dialect: dialect,
                                  includeReasoningSwitch: includeReasoningSwitch, stream: false)
        switch try await HTTP.perform(request, on: session) {
        case let .rejected(status, data, error):
            return .rejected(status: status, body: data, error: error)
        case let .success(data, _):
            guard let content = Self.decodeChatJSON(data) else { throw .badResponse }
            return .success(content)
        }
    }

    func chatStreamOutcome(model: String, _ prompt: Prompt, dialect: ChatDialect?,
                           includeReasoningSwitch: Bool = true,
                           onDelta: @escaping @Sendable (String) -> Void) async throws(EngineError) -> ChatOutcome {
        let request = chatRequest(model: model, prompt, dialect: dialect,
                                  includeReasoningSwitch: includeReasoningSwitch, stream: true)
        var attempt = 0
        while true {
            var emittedAnyChunk = false
            var failure: EngineError
            var retryable: Bool
            do {
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse else { throw EngineError.badResponse }
                if !(200..<300).contains(http.statusCode) {
                    let data = try await HTTP.readData(from: bytes, limit: 64 * 1024)
                    failure = HTTP.error(status: http.statusCode, body: data)
                    retryable = failure.isTransient
                    if !retryable {
                        if case .rejected = failure {
                            return .rejected(status: http.statusCode, body: data, error: failure)
                        }
                        throw failure
                    }
                } else {
                    let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
                    if contentType.contains("text/event-stream") {
                        var parser = SSEParser()
                        var accumulated = ""
                        for try await line in bytes.lines {
                            if Task.isCancelled { throw EngineError.cancelled }
                            switch parser.parseLine(line) {
                            case let .delta(chunk):
                                emittedAnyChunk = true
                                accumulated += chunk
                                onDelta(chunk)
                            case .done:
                                return .success(accumulated)
                            case .ignore:
                                break
                            }
                        }
                        if Task.isCancelled { throw EngineError.cancelled }
                        guard parser.sawDataEvent else { throw EngineError.badResponse }
                        return .success(accumulated)
                    } else {
                        let data = try await HTTP.readData(from: bytes)
                        if let content = Self.decodeChatJSON(data) {
                            if !content.isEmpty {
                                emittedAnyChunk = true
                                onDelta(content)
                            }
                            return .success(content)
                        }
                        if let sseText = Self.decodeBufferedSSE(data, onDelta: { chunk in
                            emittedAnyChunk = true
                            onDelta(chunk)
                        }) {
                            return .success(sseText)
                        }
                        throw EngineError.badResponse
                    }
                }
            } catch let error as URLError {
                failure = HTTP.error(error)
                retryable = !emittedAnyChunk && HTTP.isRetryable(error)
            } catch let error as EngineError {
                throw error
            } catch is CancellationError {
                throw .cancelled
            } catch {
                throw Task.isCancelled ? .cancelled : .badResponse
            }
            guard !emittedAnyChunk, attempt < 2, retryable, !Task.isCancelled else { throw failure }
            attempt += 1
            do { try await Task.sleep(for: .milliseconds(400 * attempt * attempt)) } catch { throw .cancelled }
        }
    }

    private func chatRequest(model: String, _ prompt: Prompt, dialect: ChatDialect?,
                             includeReasoningSwitch: Bool, stream: Bool) -> URLRequest {
        var body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": prompt.system],
                ["role": "user", "content": prompt.user],
            ],
            "stream": stream,
        ]
        if let dialect {
            body["temperature"] = 0
            switch dialect {
            case .standard:
                body["max_tokens"] = prompt.maxOutputTokens
            case .thinkingOff:
                body["max_tokens"] = prompt.maxOutputTokens
                if includeReasoningSwitch {
                    body["thinking"] = ["type": "disabled"]
                }
            case .openAI:
                body["max_completion_tokens"] = prompt.maxOutputTokens
                if includeReasoningSwitch {
                    body["reasoning_effort"] = "none"
                }
            }
        }
        // A short cleanup returns in a couple of seconds. 18s still covers a slow reply, and it is short enough
        // that a hung connection is retried before the pipeline deadline. Longer answers keep a full minute.
        let timeout: TimeInterval = prompt.maxOutputTokens <= 1_200 ? 18 : 60
        var request = request("chat/completions", method: "POST", timeout: timeout)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if stream {
            request.setValue("text/event-stream, application/json", forHTTPHeaderField: "Accept")
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return request
    }

    private static func decodeChatJSON(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any]
        else { return nil }
        return message["content"] as? String ?? ""
    }

    private static func decodeBufferedSSE(_ data: Data, onDelta: (String) -> Void) -> String? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var parser = SSEParser()
        var accumulated = ""
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            switch parser.parseLine(String(line)) {
            case let .delta(chunk):
                accumulated += chunk
                onDelta(chunk)
            case .done:
                return accumulated
            case .ignore:
                break
            }
        }
        return parser.sawDataEvent ? accumulated : nil
    }

    func transcribe(model: String, audio: EncodedAudio, hints: RecognitionHints) async throws(EngineError) -> String {
        let boundary = "SaidDone-\(UUID().uuidString)"
        let prompt = hints.prompt
        var body = Data()
        body.reserveCapacity(audio.data.count + 512 + (prompt?.utf8.count ?? 0))
        func field(_ name: String, _ value: String) {
            body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)
        }
        field("model", model)
        field("response_format", "json")
        if let language = hints.language { field("language", language.rawValue) }
        if let prompt { field("prompt", prompt) }
        body.append(contentsOf: ("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(audio.filename)\"\r\n"
            + "Content-Type: \(audio.mimeType)\r\n\r\n").utf8)
        body.append(audio.data)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)

        var request = request("audio/transcriptions", method: "POST", timeout: 120)
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, _) = try await HTTP.send(request, on: session)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["text"] as? String
        else { throw .badResponse }
        return text
    }

    /// The endpoint's model names, sorted.
    func models() async throws(EngineError) -> [String] {
        let (data, _) = try await HTTP.send(request("models", method: "GET", timeout: 15), on: session)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["data"] as? [[String: Any]]
        else { throw .badResponse }
        return list.compactMap { $0["id"] as? String }.sorted()
    }

    /// Lightweight connection keep-alive: prefers `HEAD /models` (zero response payload) and falls back to
    /// `GET /models` only on `405`/`501`, returning `true` if `HEAD` was rejected so the caller skips it next time.
    @discardableResult
    func prime(preferGET: Bool = false) async throws(EngineError) -> Bool {
        if !preferGET {
            switch try await HTTP.performOnce(request("models", method: "HEAD", timeout: 8), on: session) {
            case .success:
                return false
            case let .rejected(status, _, error):
                guard status == 405 || status == 501 else { throw error }
                // Server rejects HEAD; fall back to single non-retrying GET and tell caller to remember.
                switch try await HTTP.performOnce(request("models", method: "GET", timeout: 10), on: session) {
                case .success: return true
                case let .rejected(_, _, getError): throw getError
                }
            }
        }
        switch try await HTTP.performOnce(request("models", method: "GET", timeout: 10), on: session) {
        case .success: return preferGET
        case let .rejected(_, _, error): throw error
        }
    }

    private func request(_ path: String, method: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        request.timeoutInterval = timeout
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        return request
    }
}

/// Audio ready for upload.
struct EncodedAudio: Sendable {
    let data: Data
    let filename: String
    let mimeType: String
}

/// Chat over an OpenAI-compatible endpoint in the vendor's dialect.
/// A request that turns reasoning off only strips `reasoning_effort`/`thinking` on an HTTP 400 whose
/// body actually references `reasoning_effort`, `reasoning`, or `thinking` (so non-reasoning models
/// like `gpt-4o-mini` under the OpenAI preset work without silently dropping reasoning-off on GLM/GPT-5).
actor CloudChatModel: StreamingChatModel {
    private let transport: OpenAICompatible
    private let model: String
    private var dialect: ChatDialect?
    private var includeReasoningSwitch = true

    init(transport: OpenAICompatible, model: String, dialect: ChatDialect) {
        self.transport = transport
        self.model = model
        self.dialect = dialect
    }

    func reply(to prompt: Prompt) async throws(EngineError) -> String {
        try await streamReply(to: prompt, onDelta: { _ in })
    }

    func streamReply(to prompt: Prompt, onDelta: @escaping @Sendable (String) -> Void) async throws(EngineError) -> String {
        switch try await transport.chatStreamOutcome(model: model, prompt, dialect: dialect,
                                                     includeReasoningSwitch: includeReasoningSwitch,
                                                     onDelta: onDelta) {
        case let .success(text):
            return text
        case let .rejected(status, body, error):
            guard status == 400 else { throw error }
            switch dialect {
            case .standard:
                switch try await transport.chatStreamOutcome(model: model, prompt, dialect: nil, onDelta: onDelta) {
                case let .success(reply):
                    dialect = nil
                    return reply
                case let .rejected(_, _, fallbackError):
                    throw fallbackError
                }
            case .openAI, .thinkingOff:
                guard includeReasoningSwitch, Self.mentionsReasoningParameter(in: body) else { throw error }
                switch try await transport.chatStreamOutcome(model: model, prompt, dialect: dialect,
                                                             includeReasoningSwitch: false, onDelta: onDelta) {
                case let .success(reply):
                    includeReasoningSwitch = false
                    return reply
                case let .rejected(_, _, fallbackError):
                    throw fallbackError
                }
            case nil:
                throw error
            }
        }
    }

    static func mentionsReasoningParameter(in body: Data) -> Bool {
        let text = String(decoding: body, as: UTF8.self).lowercased()
        return text.contains("reasoning_effort")
            || text.contains("reasoning")
            || text.contains("thinking")
    }
}

struct CloudTranscriber: Transcriber {
    let transport: OpenAICompatible
    let model: String

    func transcribe(_ audio: AudioSamples, hints: RecognitionHints) async throws(EngineError) -> String {
        let encoded: EncodedAudio
        if let m4a = try? AudioCodec.m4a(audio) {
            encoded = EncodedAudio(data: m4a, filename: "audio.m4a", mimeType: "audio/mp4")
        } else {
            encoded = EncodedAudio(data: audio.wavData(), filename: "audio.wav", mimeType: "audio/wav")
        }
        return try await transport.transcribe(model: model, audio: encoded, hints: hints)
    }
}
