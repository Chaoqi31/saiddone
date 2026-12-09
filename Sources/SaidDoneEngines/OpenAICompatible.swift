import Foundation
import SaidDoneCore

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
        var body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": prompt.system],
                ["role": "user", "content": prompt.user],
            ],
            "stream": false,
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
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        switch try await HTTP.perform(request, on: session) {
        case let .rejected(status, data, error):
            return .rejected(status: status, body: data, error: error)
        case let .success(data, _):
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = json["choices"] as? [[String: Any]],
                  let message = choices.first?["message"] as? [String: Any]
            else { throw .badResponse }
            return .success(message["content"] as? String ?? "")
        }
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
actor CloudChatModel: ChatModel {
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
        switch try await transport.chatOutcome(model: model, prompt, dialect: dialect,
                                               includeReasoningSwitch: includeReasoningSwitch) {
        case let .success(text):
            return text
        case let .rejected(status, body, error):
            guard status == 400 else { throw error }
            switch dialect {
            case .standard:
                let reply = try await transport.chat(model: model, prompt, dialect: nil)
                dialect = nil
                return reply
            case .openAI, .thinkingOff:
                guard includeReasoningSwitch, Self.mentionsReasoningParameter(in: body) else { throw error }
                let reply = try await transport.chat(model: model, prompt, dialect: dialect,
                                                     includeReasoningSwitch: false)
                includeReasoningSwitch = false
                return reply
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
