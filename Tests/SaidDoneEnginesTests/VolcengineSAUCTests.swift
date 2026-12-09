import Foundation
import os
import SaidDoneCore
import Testing
@testable import SaidDoneEngines

struct VolcengineSAUCTests {
    private static func makeServerResponseFrame(
        flags: UInt8,
        sequence: Int32? = nil,
        jsonObject: [String: Any],
        gzipPayload: Bool = false
    ) throws -> Data {
        let raw = try JSONSerialization.data(withJSONObject: jsonObject)
        let payload = gzipPayload ? try VolcengineSAUCProtocol.gzip(raw) : raw
        let byte2: UInt8 = (VolcengineSAUCProtocol.serializationJSON << 4)
            | (gzipPayload ? VolcengineSAUCProtocol.compressionGzip : VolcengineSAUCProtocol.compressionNone)

        var frame = Data([
            VolcengineSAUCProtocol.versionAndHeaderSize,
            (VolcengineSAUCProtocol.messageFullServerResponse << 4) | (flags & 0x0F),
            byte2,
            0x00,
        ])
        if let sequence {
            var beSeq = UInt32(bitPattern: sequence).bigEndian
            withUnsafeBytes(of: &beSeq) { frame.append(contentsOf: $0) }
        }
        var beSize = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &beSize) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }

    private static func makeServerErrorFrame(code: UInt32, message: String, gzipMessage: Bool = false) throws -> Data {
        let raw = Data(message.utf8)
        let payload = gzipMessage ? try VolcengineSAUCProtocol.gzip(raw) : raw
        let byte2: UInt8 = gzipMessage ? VolcengineSAUCProtocol.compressionGzip : VolcengineSAUCProtocol.compressionNone
        var frame = Data([
            VolcengineSAUCProtocol.versionAndHeaderSize,
            VolcengineSAUCProtocol.messageServerError << 4,
            byte2,
            0x00,
        ])
        var beCode = code.bigEndian
        withUnsafeBytes(of: &beCode) { frame.append(contentsOf: $0) }
        var beSize = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &beSize) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }

    @Test func fullClientRequestFrameEncodesHeaderGzipJSONAndHotwords() throws {
        let hints = RecognitionHints(language: .chinese, vocabulary: ["SaidDone", "WhisperKit"])
        let frame = try VolcengineSAUCProtocol.encodeFullClientRequest(uid: "app-42", hints: hints, compress: true)
        #expect(frame[0] == 0x11)
        #expect(frame[1] == 0x10)
        #expect(frame[2] == 0x11)
        #expect(frame[3] == 0x00)

        let payloadLen = (UInt32(frame[4]) << 24) | (UInt32(frame[5]) << 16) | (UInt32(frame[6]) << 8) | UInt32(frame[7])
        #expect(Int(payloadLen) == frame.count - 8)
        let inflated = try VolcengineSAUCProtocol.gunzip(Data(frame[8...]))
        let json = try #require(try JSONSerialization.jsonObject(with: inflated) as? [String: Any])
        #expect((json["user"] as? [String: Any])?["uid"] as? String == "app-42")
        let audio = try #require(json["audio"] as? [String: Any])
        #expect(audio["format"] as? String == "pcm")
        #expect(audio["rate"] as? Int == 16_000)
        #expect(audio["bits"] as? Int == 16)
        #expect(audio["channel"] as? Int == 1)
        let request = try #require(json["request"] as? [String: Any])
        #expect(request["model_name"] as? String == "bigmodel")
        #expect(request["enable_itn"] as? Bool == true)
        #expect(request["enable_punc"] as? Bool == true)
        let context = try #require((request["corpus"] as? [String: String])?["context"])
        #expect(context == #"{"hotwords":[{"word":"SaidDone"},{"word":"WhisperKit"}]}"#)

        let plain = try VolcengineSAUCProtocol.encodeFullClientRequest(uid: "", hints: RecognitionHints(), compress: false)
        #expect(plain[2] == 0x10)
        let plainJSON = try #require(try JSONSerialization.jsonObject(with: Data(plain[8...])) as? [String: Any])
        #expect((plainJSON["user"] as? [String: Any])?["uid"] as? String == "SaidDone")
        #expect((plainJSON["request"] as? [String: Any])?["corpus"] == nil)
    }

    @Test func audioFrameAndPCM16ConversionEncodeHeaderFlagsAndSamples() {
        let samples: [Float] = [-1.5, -1.0, 0.0, .nan, 0.5, 1.0, 2.0]
        let pcm = VolcengineSAUCProtocol.pcm16LE(from: samples[...])
        #expect(pcm.count == samples.count * 2)
        let decoded: [Int16] = pcm.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Int16.self)).map { Int16(littleEndian: $0) }
        }
        #expect(decoded[0] == -32767)
        #expect(decoded[1] == -32767)
        #expect(decoded[2] == 0)
        #expect(decoded[3] == 0)
        #expect(abs(Int(decoded[4]) - 16383) <= 1)
        #expect(decoded[5] == 32767)
        #expect(decoded[6] == 32767)

        let normal = VolcengineSAUCProtocol.encodeAudioFrame(pcm, isLast: false)
        #expect(Array(normal.prefix(4)) == [0x11, 0x20, 0x00, 0x00])
        #expect(normal.count == 8 + pcm.count)

        let last = VolcengineSAUCProtocol.encodeAudioFrame(Data(), isLast: true)
        #expect(Array(last.prefix(4)) == [0x11, 0x22, 0x00, 0x00])
        #expect(last.count == 8)
    }

    @Test func serverResponseAndErrorFramesDecodePlainGzipAndSequenceFlags() throws {
        let partialData = try Self.makeServerResponseFrame(
            flags: 0x1,
            sequence: 2,
            jsonObject: ["result": ["text": "你好"]],
            gzipPayload: false
        )
        let partial = try VolcengineSAUCProtocol.decodeServerFrame(partialData)
        if case let .response(resp) = partial {
            #expect(resp.sequence == 2)
            #expect(!resp.isFinal)
            #expect(resp.text == "你好")
        } else {
            Issue.record("expected .response")
        }

        let finalData = try Self.makeServerResponseFrame(
            flags: 0x3,
            sequence: -3,
            jsonObject: ["result": ["text": "你好世界。"]],
            gzipPayload: true
        )
        let final = try VolcengineSAUCProtocol.decodeServerFrame(finalData)
        if case let .response(resp) = final {
            #expect(resp.sequence == -3)
            #expect(resp.isFinal)
            #expect(resp.text == "你好世界。")
        } else {
            Issue.record("expected .response")
        }

        let finalNoSeq = try Self.makeServerResponseFrame(
            flags: 0x2,
            sequence: nil,
            jsonObject: ["result": ["text": "完成"]],
            gzipPayload: false
        )
        if case let .response(resp) = try VolcengineSAUCProtocol.decodeServerFrame(finalNoSeq) {
            #expect(resp.sequence == nil)
            #expect(resp.isFinal)
            #expect(resp.text == "完成")
        } else {
            Issue.record("expected .response")
        }

        let errPlain = try Self.makeServerErrorFrame(code: 45000030, message: "resource not granted", gzipMessage: false)
        #expect(try VolcengineSAUCProtocol.decodeServerFrame(errPlain) == .error(code: 45000030, message: "resource not granted"))

        let errGzip = try Self.makeServerErrorFrame(code: 55000031, message: "busy", gzipMessage: true)
        #expect(try VolcengineSAUCProtocol.decodeServerFrame(errGzip) == .error(code: 55000031, message: "busy"))

        #expect(throws: VolcengineSAUCProtocol.ProtocolError.truncatedFrame) {
            _ = try VolcengineSAUCProtocol.decodeServerFrame(Data([0x11, 0x90]))
        }
    }

    @Test func streamingRequestSetsSAUCHeadersForBothAuthModes() {
        let server = StubServer { _ in .http(200) }
        let singleKey = VolcengineTranscriber(appID: "", key: "sk-volc", session: server.session)
        let req1 = singleKey.streamingRequest(connectID: "cid-1")
        #expect(req1.url == VolcengineTranscriber.sauc)
        #expect(req1.value(forHTTPHeaderField: "X-Api-Key") == "sk-volc")
        #expect(req1.value(forHTTPHeaderField: "X-Api-App-Key") == nil)
        #expect(req1.value(forHTTPHeaderField: "X-Api-Resource-Id") == "volc.bigasr.sauc.duration")
        #expect(req1.value(forHTTPHeaderField: "X-Api-Connect-Id") == "cid-1")

        let legacy = VolcengineTranscriber(appID: "app-1", key: "access-1", session: server.session)
        let req2 = legacy.streamingRequest(connectID: "cid-2")
        #expect(req2.value(forHTTPHeaderField: "X-Api-App-Key") == "app-1")
        #expect(req2.value(forHTTPHeaderField: "X-Api-Access-Key") == "access-1")
        #expect(req2.value(forHTTPHeaderField: "X-Api-Key") == nil)
    }

    @Test func streamingSessionStreams200msPCMFramesAndReturnsFinalTextWithoutHTTP() async throws {
        let httpServer = StubServer { _ in
            .json(["result": ["text": "should not use http"]], headers: ["X-Api-Status-Code": "20000000"])
        }
        let partial = try Self.makeServerResponseFrame(flags: 0x1, sequence: 1, jsonObject: ["result": ["text": "你好"]])
        let final = try Self.makeServerResponseFrame(flags: 0x3, sequence: -2, jsonObject: ["result": ["text": "你好，世界。"]], gzipPayload: true)
        let socket = MockSAUCWebSocket(onLastPacket: [partial, final])

        var transcriber = VolcengineTranscriber(
            appID: "",
            key: "token",
            session: httpServer.session,
            endpoint: httpServer.baseURL
        )
        transcriber.makeWebSocket = { _ in socket }

        let session = try await transcriber.startSession(hints: RecognitionHints(vocabulary: ["SaidDone"]))
        let samples = (0..<7_000).map { Float(sin(Double($0) * 0.05) * 0.3) }
        await session.feed(Array(samples[0..<4_000]))
        await session.feed(Array(samples[4_000..<7_000]))
        let text = try await session.finish()

        #expect(text == "你好，世界。")
        #expect(httpServer.received.isEmpty, "successful SAUC WebSocket stream must never invoke HTTP fallback")

        let sent = socket.sentFrames
        #expect(sent.count == 4)
        #expect(sent[0][1] == 0x10)
        #expect(sent[1][1] == 0x20 && sent[1].count == 8 + 6_400)
        #expect(sent[2][1] == 0x20 && sent[2].count == 8 + 6_400)
        #expect(sent[3][1] == 0x22 && sent[3].count == 8 + 1_200)
        #expect(socket.closed)
    }

    @Test func streamingSessionFallsBackToHTTPOnSAUCErrorFrame() async throws {
        let httpServer = StubServer { _ in
            .json(["result": ["text": "HTTP 回退成功"]], headers: ["X-Api-Status-Code": "20000000"])
        }
        let errFrame = try Self.makeServerErrorFrame(code: 45000030, message: "resource volc.bigasr.sauc.duration not granted")
        let socket = MockSAUCWebSocket(immediateResponses: [errFrame])

        var transcriber = VolcengineTranscriber(
            appID: "",
            key: "token",
            session: httpServer.session,
            endpoint: httpServer.baseURL
        )
        transcriber.makeWebSocket = { _ in socket }

        let session = try await transcriber.startSession(hints: RecognitionHints())
        let speech = (0..<8_000).map { Float(sin(Double($0) * 0.05) * 0.3) }
        await session.feed(speech)
        let text = try await session.finish()

        #expect(text == "HTTP 回退成功")
        #expect(httpServer.received.count == 1, "SAUC rejection must transparently fall back to flash HTTP")
    }

    @Test func streamingSessionFallsBackToHTTPOnSendDropOrTimeout() async throws {
        let dropServer = StubServer { _ in
            .json(["result": ["text": "掉线回退成功"]], headers: ["X-Api-Status-Code": "20000000"])
        }
        let failingSocket = MockSAUCWebSocket(failOnSendAfter: 1)
        var dropTranscriber = VolcengineTranscriber(
            appID: "",
            key: "token",
            session: dropServer.session,
            endpoint: dropServer.baseURL
        )
        dropTranscriber.makeWebSocket = { _ in failingSocket }

        let dropSession = try await dropTranscriber.startSession(hints: RecognitionHints())
        await dropSession.feed([Float](repeating: 0.2, count: 6_400))
        #expect(try await dropSession.finish() == "掉线回退成功")
        #expect(dropServer.received.count == 1)

        let timeoutServer = StubServer { _ in
            .json(["result": ["text": "超时回退成功"]], headers: ["X-Api-Status-Code": "20000000"])
        }
        let silentSocket = MockSAUCWebSocket(onLastPacket: [])
        var timeoutTranscriber = VolcengineTranscriber(
            appID: "",
            key: "token",
            session: timeoutServer.session,
            endpoint: timeoutServer.baseURL
        )
        timeoutTranscriber.streamingFinishTimeout = .milliseconds(40)
        timeoutTranscriber.makeWebSocket = { _ in silentSocket }

        let timeoutSession = try await timeoutTranscriber.startSession(hints: RecognitionHints())
        await timeoutSession.feed([Float](repeating: 0.2, count: 3_200))
        #expect(try await timeoutSession.finish() == "超时回退成功")
        #expect(timeoutServer.received.count == 1)
    }

    @Test func cancelClosesWebSocketImmediatelyWithoutHTTPFallback() async throws {
        let httpServer = StubServer { _ in
            .json(["result": ["text": "must not run"]], headers: ["X-Api-Status-Code": "20000000"])
        }
        let socket = MockSAUCWebSocket(onLastPacket: [])
        var transcriber = VolcengineTranscriber(
            appID: "",
            key: "token",
            session: httpServer.session,
            endpoint: httpServer.baseURL
        )
        transcriber.makeWebSocket = { _ in socket }

        let session = try await transcriber.startSession(hints: RecognitionHints())
        await session.feed([Float](repeating: 0.2, count: 4_000))
        await session.cancel()
        #expect(socket.closed)
        #expect(await failure { _ = try await session.finish() } == .cancelled)
        #expect(httpServer.received.isEmpty, "user cancel must never trigger HTTP fallback")

        let unkeyed = VolcengineTranscriber(appID: "", key: "", session: httpServer.session)
        #expect(await failure { _ = try await unkeyed.startSession(hints: RecognitionHints()) } == .missingCredential)
    }
}

private final class MockSAUCWebSocket: SAUCWebSocket {
    private struct State {
        var sent: [Data] = []
        var closed = false
        var failOnSendAfter: Int?
        var incoming: [Result<Data, any Error>]
        var onLastPacket: [Data]
        var waiter: CheckedContinuation<Data, any Error>?
    }

    private let state: OSAllocatedUnfairLock<State>

    init(immediateResponses: [Data] = [], onLastPacket: [Data] = [], failOnSendAfter: Int? = nil) {
        self.state = OSAllocatedUnfairLock(initialState: State(
            failOnSendAfter: failOnSendAfter,
            incoming: immediateResponses.map { .success($0) },
            onLastPacket: onLastPacket
        ))
    }

    var sentFrames: [Data] { state.withLock { $0.sent } }
    var closed: Bool { state.withLock { $0.closed } }

    func send(_ data: Data) async throws {
        let (shouldFail, toDeliver): (Bool, CheckedContinuation<Data, any Error>?) = state.withLock { s in
            if s.closed { return (true, nil) }
            if let limit = s.failOnSendAfter, s.sent.count >= limit {
                return (true, nil)
            }
            s.sent.append(data)
            if data.count >= 2, data[1] == 0x22, !s.onLastPacket.isEmpty {
                let queued = s.onLastPacket.map { Result<Data, any Error>.success($0) }
                s.onLastPacket.removeAll()
                s.incoming.append(contentsOf: queued)
                if let waiter = s.waiter, !s.incoming.isEmpty {
                    s.waiter = nil
                    return (false, waiter)
                }
            }
            return (false, nil)
        }
        if shouldFail {
            throw URLError(.networkConnectionLost)
        }
        if let waiter = toDeliver {
            let next = state.withLock { s -> Result<Data, any Error>? in
                s.incoming.isEmpty ? nil : s.incoming.removeFirst()
            }
            if let next {
                waiter.resume(with: next)
            }
        }
    }

    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let immediate: Result<Data, any Error>? = state.withLock { s in
                if !s.incoming.isEmpty {
                    return s.incoming.removeFirst()
                }
                if s.closed {
                    return .failure(URLError(.cancelled))
                }
                s.waiter = continuation
                return nil
            }
            if let immediate {
                continuation.resume(with: immediate)
            }
        }
    }

    func close() {
        let waiter: CheckedContinuation<Data, any Error>? = state.withLock { s in
            s.closed = true
            let w = s.waiter
            s.waiter = nil
            return w
        }
        waiter?.resume(throwing: URLError(.cancelled))
    }
}
