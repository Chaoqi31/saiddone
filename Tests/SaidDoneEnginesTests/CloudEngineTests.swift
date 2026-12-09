import Foundation
import SaidDoneCore
import Testing
@testable import SaidDoneEngines

private let prompt = Prompt(system: "rules", user: "<transcription>hi</transcription>", maxOutputTokens: 512)
private var ok: [String: Any] { ["choices": [["message": ["content": "Hi."]]]] }

private func chat(_ server: StubServer, _ dialect: ChatDialect) -> CloudChatModel {
    CloudChatModel(transport: OpenAICompatible(baseURL: server.baseURL, key: "sk-test", session: server.session),
                   model: "m1", dialect: dialect)
}

struct OpenAICompatibleTests {
    @Test func chatSpeaksTheVendorDialect() async throws {
        let server = StubServer { _ in .json(ok) }
        #expect(try await chat(server, .thinkingOff).reply(to: prompt) == "Hi.")
        let sent = try #require(server.received.first)
        #expect(sent.request.url?.absoluteString == "https://\(server.host)/v1/chat/completions")
        #expect(sent.request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        #expect(sent.json["model"] as? String == "m1")
        #expect(sent.json["max_tokens"] as? Int == 512)
        #expect(sent.json["temperature"] as? Int == 0)
        #expect(sent.request.timeoutInterval == 18)
        #expect((sent.json["thinking"] as? [String: String]) == ["type": "disabled"])
        let messages = try #require(sent.json["messages"] as? [[String: String]])
        #expect(messages == [["role": "system", "content": "rules"], ["role": "user", "content": prompt.user]])
    }

    @Test func openAIUsesItsOwnParameterNames() async throws {
        let server = StubServer { _ in .json(ok) }
        _ = try await chat(server, .openAI).reply(to: prompt)
        let body = try #require(server.received.first).json
        #expect(body["max_completion_tokens"] as? Int == 512)
        #expect(body["reasoning_effort"] as? String == "none")
        #expect(body["max_tokens"] == nil && body["thinking"] == nil)
    }

    @Test func aNonReasoningRejectionOnThinkingOffKeepsThinkingOff() async {
        let server = StubServer { received in
            received.json["thinking"] == nil
                ? .json(ok)
                : .json(["error": ["message": "unsupported parameter: temperature"]], status: 400)
        }
        let model = chat(server, .thinkingOff)
        #expect(await failure { _ = try await model.reply(to: prompt) } == .rejected("unsupported parameter: temperature"))
        #expect(await failure { _ = try await model.reply(to: prompt) } == .rejected("unsupported parameter: temperature"))
        let bodies = server.received.map(\.json)
        #expect(bodies.count == 2, "a non-reasoning 400 must not silently drop thinking=disabled")
        #expect((bodies[0]["thinking"] as? [String: String]) == ["type": "disabled"])
        #expect((bodies[1]["thinking"] as? [String: String]) == ["type": "disabled"])
    }

    @Test func aThinkingSpecific400StripsOnlyThinkingAndRemembers() async throws {
        let server = StubServer { received in
            received.json["thinking"] == nil
                ? .json(ok)
                : .json(["error": ["message": "unknown field thinking"]], status: 400)
        }
        let model = chat(server, .thinkingOff)
        #expect(try await model.reply(to: prompt) == "Hi.")
        #expect(try await model.reply(to: prompt) == "Hi.")
        let bodies = server.received.map(\.json)
        #expect(bodies.count == 3)
        #expect((bodies[0]["thinking"] as? [String: String]) == ["type": "disabled"])
        #expect(bodies[1]["thinking"] == nil && bodies[1]["max_tokens"] as? Int == 512 && bodies[1]["temperature"] as? Int == 0)
        #expect(bodies[2]["thinking"] == nil && bodies[2]["max_tokens"] as? Int == 512)
    }

    @Test func aRejectedReasoningSwitchStaysOffForUnrelated400() async {
        let server = StubServer { _ in .json(["error": ["message": "unsupported"]], status: 400) }
        let model = chat(server, .openAI)
        #expect(await failure { _ = try await model.reply(to: prompt) } == .rejected("unsupported"))
        let body = server.received.map(\.json)
        #expect(body.count == 1)
        #expect(body[0]["reasoning_effort"] as? String == "none")
    }

    @Test func aReasoningEffort400StripsOnlyReasoningEffortAndRemembers() async throws {
        let server = StubServer { received in
            received.json["reasoning_effort"] == nil
                ? .json(ok)
                : .json(["error": ["message": "Unsupported parameter: 'reasoning_effort' is not supported with this model."]], status: 400)
        }
        let model = chat(server, .openAI)
        #expect(try await model.reply(to: prompt) == "Hi.")
        #expect(try await model.reply(to: prompt) == "Hi.")
        let bodies = server.received.map(\.json)
        #expect(bodies.count == 3)
        #expect(bodies[0]["reasoning_effort"] as? String == "none")
        #expect(bodies[1]["reasoning_effort"] == nil
                && bodies[1]["max_completion_tokens"] as? Int == 512
                && bodies[1]["temperature"] as? Int == 0)
        #expect(bodies[2]["reasoning_effort"] == nil && bodies[2]["max_completion_tokens"] as? Int == 512)
    }

    @Test func non400NeverTriggersReasoningFallback() async {
        let server = StubServer { _ in
            .json(["error": ["message": "model thinking-pro not found"]], status: 404)
        }
        let model = chat(server, .thinkingOff)
        #expect(await failure { _ = try await model.reply(to: prompt) } == .rejected("model thinking-pro not found"))
        #expect(server.received.count == 1)
    }

    @Test func aRejectedStandardRequestFallsBackToPlainAndStaysPlain() async throws {
        let server = StubServer { received in
            received.json["max_tokens"] == nil ? .json(ok) : .json(["error": ["message": "unsupported"]], status: 400)
        }
        let model = chat(server, .standard)
        #expect(try await model.reply(to: prompt) == "Hi.")
        #expect(try await model.reply(to: prompt) == "Hi.")
        let bodies = server.received.map(\.json)
        #expect(bodies.count == 3)
        #expect(bodies[1]["max_tokens"] == nil && bodies[1]["temperature"] == nil, "plain carries model and messages only")
        #expect(bodies[2]["max_tokens"] == nil && bodies[2]["thinking"] == nil)
    }

    @Test func statusCodesMapToEngineErrors() async {
        let unauthorized = StubServer { _ in .http(401) }
        #expect(await failure { _ = try await chat(unauthorized, .standard).reply(to: prompt) } == .unauthorized)
        #expect(unauthorized.received.count == 1, "auth failures are not retried")

        let missing = StubServer { _ in .json(["error": ["message": "model not found"]], status: 404) }
        #expect(await failure { _ = try await chat(missing, .standard).reply(to: prompt) } == .rejected("model not found"))

        let garbage = StubServer { _ in .http(200, body: Data("<html>".utf8)) }
        #expect(await failure { _ = try await chat(garbage, .standard).reply(to: prompt) } == .badResponse)
    }

    @Test func transientFailuresAreRetriedTwice() async throws {
        let flaky = StubServer { _ in .http(429) }
        #expect(await failure { _ = try await chat(flaky, .standard).reply(to: prompt) } == .rateLimited)
        #expect(flaky.received.count == 3)

        let recovering = StubServer { [counter = Counter()] _ in counter.next() == 1 ? .failure(.networkConnectionLost) : .json(ok) }
        #expect(try await chat(recovering, .standard).reply(to: prompt) == "Hi.")
        #expect(recovering.received.count == 2)

        let recoveringTimeout = StubServer { [counter = Counter()] _ in counter.next() == 1 ? .failure(.timedOut) : .json(ok) }
        #expect(try await chat(recoveringTimeout, .standard).reply(to: prompt) == "Hi.")
        #expect(recoveringTimeout.received.count == 2)
    }

    @Test func quotaExhausted429FailsFastAsRejectedWhileRateLimit429Retries() async {
        let insufficientQuota = StubServer { _ in
            .json([
                "error": [
                    "message": "You exceeded your current quota, please check your plan and billing details.",
                    "type": "insufficient_quota",
                    "code": "insufficient_quota",
                ],
            ], status: 429)
        }
        #expect(await failure { _ = try await chat(insufficientQuota, .openAI).reply(to: prompt) }
                == .rejected("You exceeded your current quota, please check your plan and billing details."))
        #expect(insufficientQuota.received.count == 1, "quota exhaustion must fail fast with 0 retries")

        let noCredits = StubServer { _ in
            .json([
                "error": [
                    "message": "No credits remaining on this account.",
                    "code": "credit_balance_exhausted",
                ],
            ], status: 429)
        }
        #expect(await failure { _ = try await chat(noCredits, .standard).reply(to: prompt) }
                == .rejected("No credits remaining on this account."))
        #expect(noCredits.received.count == 1)

        let throttled = StubServer { _ in
            .json([
                "error": [
                    "message": "Rate limit reached for requests per min (RPM). Please try again in 1s.",
                    "code": "rate_limit_exceeded",
                ],
            ], status: 429)
        }
        #expect(await failure { _ = try await chat(throttled, .openAI).reply(to: prompt) } == .rateLimited)
        #expect(throttled.received.count == 3, "normal rate-limit 429 must still retry twice")
    }

    @Test func offlineDnsAndTlsErrorsFailFastWithoutRetrying() async {
        let failFastCodes: [URLError.Code] = [
            .notConnectedToInternet,
            .cannotFindHost,
            .cannotConnectToHost,
            .dnsLookupFailed,
            .secureConnectionFailed,
            .serverCertificateUntrusted,
        ]
        for code in failFastCodes {
            let server = StubServer { _ in .failure(code) }
            #expect(await failure { _ = try await chat(server, .standard).reply(to: prompt) } == .offline)
            #expect(server.received.count == 1, "URLError \(code.rawValue) must fail fast with 0 retries")
        }
    }

    @Test func transcriptionUploadsAudioWithHints() async throws {
        let server = StubServer { _ in .json(["text": "你好 Vercel"]) }
        let transcriber = CloudTranscriber(
            transport: OpenAICompatible(baseURL: server.baseURL, key: "sk", session: server.session), model: "gpt-transcribe")
        let audio = AudioSamples(samples: (0..<16_000).map { sin(Float($0) * 0.1) * 0.3 })
        let text = try await transcriber.transcribe(audio, hints: RecognitionHints(language: .chinese,
                                                                                   vocabulary: ["Vercel", "SaidDone"]))
        #expect(text == "你好 Vercel")
        let sent = try #require(server.received.first)
        #expect(sent.request.url?.path == "/v1/audio/transcriptions")
        let form = String(decoding: sent.body, as: UTF8.self)
        for part in ["name=\"model\"\r\n\r\ngpt-transcribe", "name=\"language\"\r\n\r\nzh",
                     "name=\"prompt\"\r\n\r\n我们刚才聊到了 Vercel 和 SaidDone。", "filename=\"audio.m4a\""] {
            #expect(form.contains(part), "form carries \(part)")
        }
    }

    @Test func modelListIsSorted() async throws {
        let server = StubServer { _ in .json(["data": [["id": "b"], ["id": "a"]]]) }
        let transport = OpenAICompatible(baseURL: server.baseURL, key: "", session: server.session)
        #expect(try await transport.models() == ["a", "b"])
        let sent = try #require(server.received.first)
        #expect(sent.request.httpMethod == "GET")
        #expect(sent.request.value(forHTTPHeaderField: "Authorization") == nil, "keyless servers get no header")
    }

    @Test func sseParserHandlesDeltasKeepalivesReasoningAndDone() {
        var parser = SSEParser()
        #expect(parser.parseLine("") == .ignore)
        #expect(parser.parseLine(": keep-alive") == .ignore)
        #expect(parser.parseLine("event: message") == .ignore)
        #expect(parser.parseLine(#"data: {"choices":[{"delta":{"role":"assistant","content":""}}]}"#) == .ignore)
        #expect(parser.parseLine(#"data: {"choices":[{"delta":{"reasoning_content":"hidden thought"}}]}"#) == .ignore)
        #expect(parser.parseLine(#"data: {"choices":[{"delta":{"content":"Hello"}}]}"#) == .delta("Hello"))
        #expect(parser.parseLine(#"data:{"choices":[{"delta":{"content":" world"}}]}"#) == .delta(" world"))
        #expect(parser.parseLine(#"data: {"choices":[]}"#) == .ignore)
        #expect(parser.parseLine("data: [DONE]") == .done)
        #expect(parser.isDone)
        #expect(parser.sawDataEvent)
        #expect(parser.parseLine(#"data: {"choices":[{"delta":{"content":"after done"}}]}"#) == .done)
    }

    @Test func cloudChatStreamsSSEChunksAndPreservesFallbacks() async throws {
        // 1. Multi-chunk SSE stream with keepalive, reasoning delta, content chunks, and [DONE].
        let sseServer = StubServer { _ in
            .sse([
                ": OPENROUTER PROCESSING\n\n",
                "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"reasoning_content\":\"hmm\"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"ANSWER:\\n\"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\" streaming\"}}]}\n\n",
                "data: [DONE]\n\n",
            ])
        }
        let deltas = DeltaCollector()
        let streamed = try await chat(sseServer, .openAI).streamReply(to: prompt) { deltas.append($0) }
        #expect(streamed == "ANSWER:\nHello streaming")
        #expect(deltas.values == ["ANSWER:\n", "Hello", " streaming"])
        #expect(sseServer.received.first?.json["stream"] as? Bool == true)

        // 2. JSON fallback when server ignores stream: true and replies with application/json.
        let jsonServer = StubServer { _ in
            .json(ok, headers: ["Content-Type": "application/json"])
        }
        let jsonDeltas = DeltaCollector()
        let fallback = try await chat(jsonServer, .standard).streamReply(to: prompt) { jsonDeltas.append($0) }
        #expect(fallback == "Hi.")
        #expect(jsonDeltas.values == ["Hi."])

        // 3. HTTP 400 reasoning fallback works cleanly over SSE streaming and remembers.
        let fallbackServer = StubServer { received in
            if received.json["reasoning_effort"] != nil {
                return .json(["error": ["message": "Unsupported parameter: 'reasoning_effort'"]], status: 400,
                             headers: ["Content-Type": "application/json"])
            }
            return .sse([
                "data: {\"choices\":[{\"delta\":{\"content\":\"Stream \"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\n",
                "data: [DONE]\n\n",
            ])
        }
        let fallbackModel = chat(fallbackServer, .openAI)
        let retryDeltas = DeltaCollector()
        let firstReply = try await fallbackModel.streamReply(to: prompt) { retryDeltas.append($0) }
        #expect(firstReply == "Stream ok")
        #expect(retryDeltas.values == ["Stream ", "ok"])
        let secondReply = try await fallbackModel.streamReply(to: prompt) { _ in }
        #expect(secondReply == "Stream ok")
        #expect(fallbackServer.received.count == 3)
        #expect(fallbackServer.received[2].json["reasoning_effort"] == nil)

        // 4. HTTP 429 quota exhaustion fails fast with 0 retries over streaming.
        let quotaServer = StubServer { _ in
            .json(["error": ["message": "You exceeded your current quota.", "code": "insufficient_quota"]],
                  status: 429, headers: ["Content-Type": "application/json"])
        }
        #expect(await failure { _ = try await chat(quotaServer, .openAI).streamReply(to: prompt) { _ in } }
                == .rejected("You exceeded your current quota."))
        #expect(quotaServer.received.count == 1)

        // 5. Transient 500 before any bytes stream retries and succeeds when next attempt streams.
        let flakyServer = StubServer { [counter = Counter()] _ in
            counter.next() == 1
                ? .http(503)
                : .sse([
                    "data: {\"choices\":[{\"delta\":{\"content\":\"Recovered\"}}]}\n\n",
                    "data: [DONE]\n\n",
                ])
        }
        let recoveredDeltas = DeltaCollector()
        let recovered = try await chat(flakyServer, .standard).streamReply(to: prompt) { recoveredDeltas.append($0) }
        #expect(recovered == "Recovered")
        #expect(recoveredDeltas.values == ["Recovered"])
        #expect(flakyServer.received.count == 2)

        // 6. Mid-stream disconnect after emitting a chunk must NOT retry (prevents duplicated output).
        let dropGate = DispatchSemaphore(value: 0)
        let midDropServer = StubServer { _ in
            .sse([
                "data: {\"choices\":[{\"delta\":{\"content\":\"Partial\"}}]}\n\n",
            ], failAfterChunks: .networkConnectionLost, waitBeforeFail: dropGate)
        }
        let dropDeltas = DeltaCollector()
        #expect(await failure {
            _ = try await chat(midDropServer, .standard).streamReply(to: prompt) { chunk in
                dropDeltas.append(chunk)
                dropGate.signal()
            }
        } == .offline)
        #expect(dropDeltas.values == ["Partial"])
        #expect(midDropServer.received.count == 1)
    }
}

private final class DeltaCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [String] = []
    func append(_ chunk: String) { lock.withLock { chunks.append(chunk) } }
    var values: [String] { lock.withLock { chunks } }
}

struct VolcengineTests {
    private func transcriber(appID: String, _ server: StubServer) -> VolcengineTranscriber {
        VolcengineTranscriber(appID: appID, key: "token", session: server.session, endpoint: server.baseURL,
                              retryDelay: { _ in .milliseconds(10) })
    }

    private let audio = AudioSamples(samples: [Float](repeating: 0.1, count: 8_000))

    @Test func requestCarriesCredentialsAudioAndHotwords() throws {
        let server = StubServer { _ in .http(200) }
        let newConsole = transcriber(appID: "", server).request(audio, hints: RecognitionHints(vocabulary: ["SaidDone"]))
        #expect(newConsole.value(forHTTPHeaderField: "X-Api-Key") == "token")
        #expect(newConsole.value(forHTTPHeaderField: "X-Api-App-Key") == nil)
        #expect(newConsole.value(forHTTPHeaderField: "X-Api-Resource-Id") == "volc.bigasr.auc_turbo")

        let oldConsole = transcriber(appID: "123", server).request(audio, hints: RecognitionHints())
        #expect(oldConsole.value(forHTTPHeaderField: "X-Api-App-Key") == "123")
        #expect(oldConsole.value(forHTTPHeaderField: "X-Api-Access-Key") == "token")

        let body = try #require(try JSONSerialization.jsonObject(with: newConsole.httpBody!) as? [String: Any])
        let audioField = try #require(body["audio"] as? [String: String])
        #expect(audioField["format"] == "wav")
        #expect(Data(base64Encoded: audioField["data"]!) == audio.wavData())
        let context = try #require(((body["request"] as? [String: Any])?["corpus"] as? [String: String])?["context"])
        #expect(context == #"{"hotwords":[{"word":"SaidDone"}]}"#)
    }

    @Test func statusHeaderDecidesTheOutcome() async throws {
        let success = StubServer { _ in .json(["result": ["text": "你好"]], headers: ["X-Api-Status-Code": "20000000"]) }
        #expect(try await transcriber(appID: "", success).transcribe(audio, hints: RecognitionHints()) == "你好")

        let silence = StubServer { _ in .http(200, headers: ["X-Api-Status-Code": "20000003"]) }
        #expect(try await transcriber(appID: "", silence).transcribe(audio, hints: RecognitionHints()) == "")

        let busy = StubServer { _ in .http(200, headers: ["X-Api-Status-Code": "55000031"]) }
        #expect(await failure { _ = try await transcriber(appID: "", busy).transcribe(audio, hints: RecognitionHints()) }
                == .serverBusy)
        #expect(busy.received.count == 3, "transient 55* status retries twice")

        let invalid = StubServer { _ in
            .http(200, headers: ["X-Api-Status-Code": "45000001", "X-Api-Message": "invalid audio"])
        }
        #expect(await failure { _ = try await transcriber(appID: "", invalid).transcribe(audio, hints: RecognitionHints()) }
                == .rejected("invalid audio"))
        #expect(invalid.received.count == 1, "non-55* rejection fails fast")
    }

    @Test func transient55StatusRecoversOnRetryWithFreshRequestID() async throws {
        let recovering = StubServer { [counter = Counter()] _ in
            counter.next() < 3
                ? .http(200, headers: ["X-Api-Status-Code": "55000031"])
                : .json(["result": ["text": "重试成功"]], headers: ["X-Api-Status-Code": "20000000"])
        }
        let text = try await transcriber(appID: "", recovering).transcribe(audio, hints: RecognitionHints())
        #expect(text == "重试成功")
        #expect(recovering.received.count == 3)
        let requestIDs = Set(recovering.received.compactMap { $0.request.value(forHTTPHeaderField: "X-Api-Request-Id") })
        #expect(requestIDs.count == 3)
    }

    @Test func aMissingKeyFailsBeforeAnyRequest() async {
        let server = StubServer { _ in .http(200) }
        let unkeyed = VolcengineTranscriber(appID: "", key: "", session: server.session)
        #expect(await failure { _ = try await unkeyed.transcribe(audio, hints: RecognitionHints()) } == .missingCredential)
        #expect(server.received.isEmpty)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}

struct TavilySearchTests {
    @Test func searchPostsTheQueryAndReadsTheResults() async throws {
        let server = StubServer { received in
            received.json["query"] as? String == "swift 6.2 release"
                ? .json(["results": [["title": "Swift 6.2", "url": "https://swift.org", "content": "Released."]]])
                : .http(500)
        }
        let engine = TavilySearch(key: "tv-1", session: server.session, endpoint: server.baseURL)
        let hits = try await engine.search("swift 6.2 release")
        #expect(hits == [SearchHit(title: "Swift 6.2", url: "https://swift.org", snippet: "Released.")])
        #expect(server.received.first?.request.value(forHTTPHeaderField: "Authorization") == "Bearer tv-1")
        #expect(server.received.first?.json["max_results"] as? Int == 5)
    }

    @Test func aBadPayloadIsABadResponse() async {
        let server = StubServer { _ in .http(200) }
        #expect(await failure { _ = try await TavilySearch(key: "k", session: server.session, endpoint: server.baseURL).search("q") }
                == .badResponse)
    }

    @Test func anUnauthorizedKeyMapsToUnauthorized() async {
        let server = StubServer { _ in .http(401) }
        #expect(await failure { _ = try await TavilySearch(key: "k", session: server.session, endpoint: server.baseURL).search("q") }
                == .unauthorized)
    }
}
