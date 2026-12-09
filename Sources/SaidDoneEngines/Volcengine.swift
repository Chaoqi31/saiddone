import Foundation
import SaidDoneCore
import zlib

struct VolcengineTranscriber: StreamingTranscriber {
    static let flash = URL(string: "https://openspeech.bytedance.com/api/v3/auc/bigmodel/recognize/flash")!
    static let resource = "volc.bigasr.auc_turbo"
    static let sauc = URL(string: "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async")!
    static let saucResource = "volc.bigasr.sauc.duration"

    /// Empty for consoles that issue a single API key.
    let appID: String
    let key: String
    let session: URLSession
    var endpoint = VolcengineTranscriber.flash
    var retryDelay: @Sendable (Int) -> Duration = { attempt in .milliseconds(300 * attempt * attempt) }
    var streamingEndpoint = VolcengineTranscriber.sauc
    var streamingFinishTimeout: Duration = .seconds(5)
    var makeWebSocket: (@Sendable (URLRequest) -> any SAUCWebSocket)? = nil

    func startSession(hints: RecognitionHints) async throws(EngineError) -> any TranscriptionSession {
        guard !key.isEmpty else { throw .missingCredential }
        let wsRequest = streamingRequest(connectID: UUID().uuidString)
        let factory = makeWebSocket ?? { [session] request in
            URLSessionSAUCWebSocket(task: session.webSocketTask(with: request))
        }
        return VolcengineStreamingSession(
            transcriber: self,
            hints: hints,
            socket: factory(wsRequest),
            finishTimeout: streamingFinishTimeout
        )
    }

    func streamingRequest(connectID: String) -> URLRequest {
        var request = URLRequest(url: streamingEndpoint)
        if appID.isEmpty {
            request.setValue(key, forHTTPHeaderField: "X-Api-Key")
        } else {
            request.setValue(appID, forHTTPHeaderField: "X-Api-App-Key")
            request.setValue(key, forHTTPHeaderField: "X-Api-Access-Key")
        }
        request.setValue(Self.saucResource, forHTTPHeaderField: "X-Api-Resource-Id")
        request.setValue(connectID, forHTTPHeaderField: "X-Api-Connect-Id")
        return request
    }

    func transcribe(_ audio: AudioSamples, hints: RecognitionHints) async throws(EngineError) -> String {
        guard !key.isEmpty else { throw .missingCredential }
        let baseRequest = request(audio, hints: hints)
        var attempt = 0
        while true {
            var current = baseRequest
            if attempt > 0 {
                current.setValue(UUID().uuidString, forHTTPHeaderField: "X-Api-Request-Id")
            }
            let (data, response) = try await HTTP.send(current, on: session)
            switch response.value(forHTTPHeaderField: "X-Api-Status-Code") ?? "20000000" {
            case "20000000":
                guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let result = json["result"] as? [String: Any],
                      let text = result["text"] as? String
                else { throw .badResponse }
                return text
            case "20000003", "45000002":
                return ""   // silence, or no audio at all
            case let code where code.hasPrefix("55"):
                guard attempt < 2, !Task.isCancelled else { throw .serverBusy }
                attempt += 1
                do { try await Task.sleep(for: retryDelay(attempt)) } catch { throw .cancelled }
            case let code:
                let message = response.value(forHTTPHeaderField: "X-Api-Message") ?? code
                throw .rejected(message)
            }
        }
    }

    func request(_ audio: AudioSamples, hints: RecognitionHints) -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if appID.isEmpty {
            request.setValue(key, forHTTPHeaderField: "X-Api-Key")
        } else {
            request.setValue(appID, forHTTPHeaderField: "X-Api-App-Key")
            request.setValue(key, forHTTPHeaderField: "X-Api-Access-Key")
        }
        request.setValue(Self.resource, forHTTPHeaderField: "X-Api-Resource-Id")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Api-Request-Id")
        request.setValue("-1", forHTTPHeaderField: "X-Api-Sequence")

        var options: [String: Any] = ["model_name": "bigmodel", "enable_itn": true, "enable_punc": true]
        if !hints.vocabulary.isEmpty,
           let context = try? JSONSerialization.data(withJSONObject: ["hotwords": hints.vocabulary.map { ["word": $0] }]) {
            options["corpus"] = ["context": String(decoding: context, as: UTF8.self)]
        }
        let userData = (try? JSONSerialization.data(withJSONObject: ["uid": appID.isEmpty ? "SaidDone" : appID])) ?? Data("{}".utf8)
        let optionsData = (try? JSONSerialization.data(withJSONObject: options)) ?? Data("{}".utf8)
        let audioBase64 = audio.wavData().base64EncodedData()

        // Assemble JSON bytes directly so JSONSerialization doesn't scan & slash-escape megabytes of base64.
        let prefix = Data("{\"user\":".utf8)
        let audioPrefix = Data(",\"audio\":{\"format\":\"wav\",\"data\":\"".utf8)
        let reqPrefix = Data("\"},\"request\":".utf8)
        let suffix = Data("}".utf8)

        var body = Data()
        body.reserveCapacity(prefix.count + userData.count + audioPrefix.count + audioBase64.count + reqPrefix.count + optionsData.count + suffix.count)
        body.append(prefix)
        body.append(userData)
        body.append(audioPrefix)
        body.append(audioBase64)
        body.append(reqPrefix)
        body.append(optionsData)
        body.append(suffix)
        request.httpBody = body
        return request
    }
}

protocol SAUCWebSocket: Sendable {
    func send(_ data: Data) async throws
    func receive() async throws -> Data
    func close()
}

private final class URLSessionSAUCWebSocket: SAUCWebSocket {
    private let task: URLSessionWebSocketTask

    init(task: URLSessionWebSocketTask) {
        self.task = task
        task.resume()
    }

    func send(_ data: Data) async throws {
        try await task.send(.data(data))
    }

    func receive() async throws -> Data {
        switch try await task.receive() {
        case let .data(data):
            return data
        case let .string(text):
            return Data(text.utf8)
        @unknown default:
            return Data()
        }
    }

    func close() {
        task.cancel(with: .goingAway, reason: nil)
    }
}

enum VolcengineSAUCProtocol {
    static let versionAndHeaderSize: UInt8 = 0x11
    static let messageFullClientRequest: UInt8 = 0x1
    static let messageAudioOnlyRequest: UInt8 = 0x2
    static let messageFullServerResponse: UInt8 = 0x9
    static let messageServerError: UInt8 = 0xF

    static let flagNone: UInt8 = 0x0
    static let flagPosSequence: UInt8 = 0x1
    static let flagLastNoSequence: UInt8 = 0x2
    static let flagNegSequence: UInt8 = 0x3

    static let serializationNone: UInt8 = 0x0
    static let serializationJSON: UInt8 = 0x1
    static let compressionNone: UInt8 = 0x0
    static let compressionGzip: UInt8 = 0x1

    static let sampleRate = Int(AudioSamples.targetSampleRate)
    static let audioChunkMilliseconds = 200
    static let audioChunkSamples = sampleRate * audioChunkMilliseconds / 1_000
    private static let maxDecompressedBytes = 8 * 1024 * 1024

    enum ProtocolError: Error, Equatable, Sendable {
        case truncatedFrame
        case invalidHeader
        case unknownMessageType(UInt8)
        case decompressionFailed
        case compressionFailed
    }

    struct ServerResponse: Equatable, Sendable {
        let sequence: Int32?
        let isFinal: Bool
        let text: String?
        let payload: Data
    }

    enum ServerFrame: Equatable, Sendable {
        case response(ServerResponse)
        case error(code: UInt32, message: String)
    }

    static func fullClientRequestPayload(uid: String, hints: RecognitionHints) -> Data {
        var req: [String: Any] = [
            "model_name": "bigmodel",
            "enable_itn": true,
            "enable_punc": true,
        ]
        if !hints.vocabulary.isEmpty,
           let context = try? JSONSerialization.data(withJSONObject: ["hotwords": hints.vocabulary.map { ["word": $0] }]) {
            req["corpus"] = ["context": String(decoding: context, as: UTF8.self)]
        }
        let body: [String: Any] = [
            "user": ["uid": uid.isEmpty ? "SaidDone" : uid],
            "audio": [
                "format": "pcm",
                "rate": 16_000,
                "bits": 16,
                "channel": 1,
            ],
            "request": req,
        ]
        return (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
    }

    static func encodeFullClientRequest(uid: String, hints: RecognitionHints, compress: Bool = true) throws -> Data {
        let rawJSON = fullClientRequestPayload(uid: uid, hints: hints)
        let payload: Data
        let byte2: UInt8
        if compress {
            payload = try gzip(rawJSON)
            byte2 = (serializationJSON << 4) | compressionGzip
        } else {
            payload = rawJSON
            byte2 = (serializationJSON << 4) | compressionNone
        }
        var frame = Data()
        frame.reserveCapacity(8 + payload.count)
        frame.append(versionAndHeaderSize)
        frame.append((messageFullClientRequest << 4) | flagNone)
        frame.append(byte2)
        frame.append(0x00)
        appendBigEndian(UInt32(payload.count), to: &frame)
        frame.append(payload)
        return frame
    }

    static func encodeAudioFrame(_ pcmData: Data, isLast: Bool) -> Data {
        let flags = isLast ? flagLastNoSequence : flagNone
        var frame = Data()
        frame.reserveCapacity(8 + pcmData.count)
        frame.append(versionAndHeaderSize)
        frame.append((messageAudioOnlyRequest << 4) | flags)
        frame.append((serializationNone << 4) | compressionNone)
        frame.append(0x00)
        appendBigEndian(UInt32(pcmData.count), to: &frame)
        frame.append(pcmData)
        return frame
    }

    static func pcm16LE(from samples: ArraySlice<Float>) -> Data {
        guard !samples.isEmpty else { return Data() }
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { dstRaw in
            guard let dst = dstRaw.bindMemory(to: Int16.self).baseAddress else { return }
            var idx = 0
            for sample in samples {
                let clamped: Float = sample.isNaN ? 0 : max(-1, min(1, sample))
                let scaled = Int16(clamped * 32767)
                dst[idx] = scaled.littleEndian
                idx += 1
            }
        }
        return data
    }

    static func decodeServerFrame(_ data: Data) throws -> ServerFrame {
        guard data.count >= 4 else { throw ProtocolError.truncatedFrame }
        let base = data.startIndex
        let byte0 = data[base]
        let byte1 = data[base + 1]
        let byte2 = data[base + 2]

        let headerBytes = Int(byte0 & 0x0F) * 4
        guard headerBytes >= 4, headerBytes <= data.count else { throw ProtocolError.invalidHeader }

        let messageType = (byte1 >> 4) & 0x0F
        let flags = byte1 & 0x0F
        let serialization = (byte2 >> 4) & 0x0F
        let compression = byte2 & 0x0F

        var offset = headerBytes
        switch messageType {
        case messageFullServerResponse:
            var sequence: Int32?
            if (flags & 0x01) != 0 {
                guard offset + 4 <= data.count else { throw ProtocolError.truncatedFrame }
                sequence = Int32(bitPattern: readBigEndianUInt32(data, offset: offset))
                offset += 4
            }
            guard offset + 4 <= data.count else { throw ProtocolError.truncatedFrame }
            let payloadSize = Int(readBigEndianUInt32(data, offset: offset))
            offset += 4
            guard payloadSize >= 0, offset + payloadSize <= data.count else { throw ProtocolError.truncatedFrame }

            let rawPayload = Data(data[(base + offset)..<(base + offset + payloadSize)])
            let payload: Data
            if compression == compressionGzip, !rawPayload.isEmpty {
                payload = try gunzip(rawPayload)
            } else {
                payload = rawPayload
            }

            let isFinal = (flags & 0x02) != 0 || ((sequence ?? 0) < 0)
            var text: String?
            if serialization == serializationJSON, !payload.isEmpty,
               let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
               let result = json["result"] as? [String: Any],
               let extracted = result["text"] as? String {
                text = extracted
            }
            return .response(ServerResponse(sequence: sequence, isFinal: isFinal, text: text, payload: payload))

        case messageServerError:
            guard offset + 8 <= data.count else { throw ProtocolError.truncatedFrame }
            let code = readBigEndianUInt32(data, offset: offset)
            offset += 4
            let msgSize = Int(readBigEndianUInt32(data, offset: offset))
            offset += 4
            guard msgSize >= 0, offset + msgSize <= data.count else { throw ProtocolError.truncatedFrame }

            let rawMsg = Data(data[(base + offset)..<(base + offset + msgSize)])
            let msgData: Data
            if compression == compressionGzip, !rawMsg.isEmpty, let inflated = try? gunzip(rawMsg) {
                msgData = inflated
            } else {
                msgData = rawMsg
            }
            return .error(code: code, message: String(decoding: msgData, as: UTF8.self))

        default:
            throw ProtocolError.unknownMessageType(messageType)
        }
    }

    static func gzip(_ input: Data) throws -> Data {
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            MAX_WBITS + 16,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { throw ProtocolError.compressionFailed }
        defer { deflateEnd(&stream) }

        var output = Data()
        let chunkSize = max(256, input.count + 64)
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let status: Int32 = input.withUnsafeBytes { rawIn in
            stream.next_in = UnsafeMutablePointer(mutating: rawIn.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(input.count)
            var result: Int32 = Z_OK
            repeat {
                buffer.withUnsafeMutableBufferPointer { dst in
                    stream.next_out = dst.baseAddress
                    stream.avail_out = uInt(dst.count)
                    result = deflate(&stream, Z_FINISH)
                    let produced = dst.count - Int(stream.avail_out)
                    if produced > 0, let base = dst.baseAddress {
                        output.append(base, count: produced)
                    }
                }
            } while result == Z_OK
            return result
        }
        guard status == Z_STREAM_END else { throw ProtocolError.compressionFailed }
        return output
    }

    static func gunzip(_ input: Data) throws -> Data {
        guard !input.isEmpty else { return Data() }
        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            MAX_WBITS + 32,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { throw ProtocolError.decompressionFailed }
        defer { inflateEnd(&stream) }

        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var exceededLimit = false

        let status: Int32 = input.withUnsafeBytes { rawIn in
            stream.next_in = UnsafeMutablePointer(mutating: rawIn.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(input.count)
            var result: Int32 = Z_OK
            repeat {
                buffer.withUnsafeMutableBufferPointer { dst in
                    stream.next_out = dst.baseAddress
                    stream.avail_out = uInt(dst.count)
                    result = inflate(&stream, Z_NO_FLUSH)
                    let produced = dst.count - Int(stream.avail_out)
                    if produced > 0, let base = dst.baseAddress {
                        if output.count + produced > maxDecompressedBytes {
                            exceededLimit = true
                        } else {
                            output.append(base, count: produced)
                        }
                    }
                }
            } while result == Z_OK && !exceededLimit
            return result
        }
        guard !exceededLimit, status == Z_STREAM_END else { throw ProtocolError.decompressionFailed }
        return output
    }

    private static func appendBigEndian(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func readBigEndianUInt32(_ data: Data, offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return (UInt32(data[i]) << 24)
            | (UInt32(data[i + 1]) << 16)
            | (UInt32(data[i + 2]) << 8)
            | UInt32(data[i + 3])
    }
}

actor VolcengineStreamingSession: TranscriptionSession {
    private let transcriber: VolcengineTranscriber
    private let hints: RecognitionHints
    private let finishTimeout: Duration

    private var socket: (any SAUCWebSocket)?
    private var receiverTask: Task<Void, Never>?
    private var handshakeSent = false
    private var wsFailed = false
    private var receivedFinal = false
    private var receiverDone = false
    private var latestText: String?
    private var finishWaiter: CheckedContinuation<Void, Never>?

    private var pendingPCM: [Float] = []
    private var bufferedSamples: [Float] = []
    private var isFinished = false
    private var isCancelled = false

    init(
        transcriber: VolcengineTranscriber,
        hints: RecognitionHints,
        socket: any SAUCWebSocket,
        finishTimeout: Duration
    ) {
        self.transcriber = transcriber
        self.hints = hints
        self.socket = socket
        self.finishTimeout = finishTimeout
        Task { await self.startReceiver() }
    }

    private func startReceiver() {
        guard !isCancelled, !wsFailed, receiverTask == nil, let socket else { return }
        receiverTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await socket.receive()
                    let frame = try VolcengineSAUCProtocol.decodeServerFrame(message)
                    guard let self else { return }
                    let stop = await self.handleServerFrame(frame)
                    if stop { return }
                } catch {
                    await self?.markWebSocketFailed()
                    return
                }
            }
        }
    }

    private func handleServerFrame(_ frame: VolcengineSAUCProtocol.ServerFrame) -> Bool {
        switch frame {
        case let .response(response):
            if let text = response.text {
                latestText = text
            }
            if response.isFinal {
                receivedFinal = true
                receiverDone = true
                resumeFinishWaiter()
                return true
            }
            return false
        case .error:
            markWebSocketFailed()
            return true
        }
    }

    private func markWebSocketFailed() {
        wsFailed = true
        receiverDone = true
        socket?.close()
        socket = nil
        pendingPCM.removeAll(keepingCapacity: false)
        resumeFinishWaiter()
    }

    private func resumeFinishWaiter() {
        guard let waiter = finishWaiter else { return }
        finishWaiter = nil
        waiter.resume()
    }

    private func ensureHandshakeSent() async {
        guard !handshakeSent, !wsFailed, !isCancelled, let socket else { return }
        startReceiver()
        handshakeSent = true
        do {
            let packet = try VolcengineSAUCProtocol.encodeFullClientRequest(
                uid: transcriber.appID,
                hints: hints,
                compress: true
            )
            try await socket.send(packet)
        } catch {
            markWebSocketFailed()
        }
    }

    func feed(_ samples: [Float]) async {
        guard !isCancelled, !isFinished, !samples.isEmpty else { return }
        bufferedSamples.append(contentsOf: samples)
        guard !wsFailed else { return }

        await ensureHandshakeSent()
        guard !wsFailed, !isCancelled else { return }

        pendingPCM.append(contentsOf: samples)
        var consumed = 0
        while pendingPCM.count - consumed >= VolcengineSAUCProtocol.audioChunkSamples {
            let chunk = pendingPCM[consumed..<(consumed + VolcengineSAUCProtocol.audioChunkSamples)]
            consumed += VolcengineSAUCProtocol.audioChunkSamples
            let frame = VolcengineSAUCProtocol.encodeAudioFrame(
                VolcengineSAUCProtocol.pcm16LE(from: chunk),
                isLast: false
            )
            do {
                guard let socket else { markWebSocketFailed(); return }
                try await socket.send(frame)
            } catch {
                markWebSocketFailed()
                return
            }
        }
        if consumed > 0 {
            pendingPCM.removeFirst(consumed)
        }
    }

    func finish() async throws(EngineError) -> String {
        if isCancelled || Task.isCancelled {
            await cancel()
            throw .cancelled
        }
        isFinished = true

        if !wsFailed {
            await ensureHandshakeSent()
        }

        if !wsFailed, !isCancelled, let socket {
            do {
                var offset = 0
                while pendingPCM.count - offset > VolcengineSAUCProtocol.audioChunkSamples {
                    let chunk = pendingPCM[offset..<(offset + VolcengineSAUCProtocol.audioChunkSamples)]
                    offset += VolcengineSAUCProtocol.audioChunkSamples
                    let frame = VolcengineSAUCProtocol.encodeAudioFrame(
                        VolcengineSAUCProtocol.pcm16LE(from: chunk),
                        isLast: false
                    )
                    try await socket.send(frame)
                }
                let tailSlice = pendingPCM[offset..<pendingPCM.count]
                pendingPCM.removeAll(keepingCapacity: false)
                let lastFrame = VolcengineSAUCProtocol.encodeAudioFrame(
                    VolcengineSAUCProtocol.pcm16LE(from: tailSlice),
                    isLast: true
                )
                try await socket.send(lastFrame)
            } catch {
                markWebSocketFailed()
            }
        }

        if !wsFailed, !receiverDone, !isCancelled {
            let timeout = finishTimeout
            let timer = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                await self?.onFinishTimeout()
            }
            await withTaskCancellationHandler {
                await waitForReceiver()
            } onCancel: {
                Task { await self.cancel() }
            }
            timer.cancel()
        }

        socket?.close()
        socket = nil
        receiverTask?.cancel()
        receiverTask = nil

        if isCancelled || Task.isCancelled {
            bufferedSamples.removeAll(keepingCapacity: false)
            throw .cancelled
        }

        if !wsFailed, receivedFinal {
            bufferedSamples.removeAll(keepingCapacity: false)
            return latestText ?? ""
        }

        let fallbackAudio = AudioSamples(samples: bufferedSamples).trimmedSilence()
        bufferedSamples.removeAll(keepingCapacity: false)
        return try await transcriber.transcribe(fallbackAudio, hints: hints)
    }

    private func waitForReceiver() async {
        if receiverDone || isCancelled { return }
        await withCheckedContinuation { continuation in
            if receiverDone || isCancelled {
                continuation.resume()
            } else {
                finishWaiter = continuation
            }
        }
    }

    private func onFinishTimeout() {
        guard !receiverDone else { return }
        markWebSocketFailed()
    }

    func cancel() async {
        isCancelled = true
        isFinished = true
        receiverDone = true
        socket?.close()
        socket = nil
        receiverTask?.cancel()
        receiverTask = nil
        pendingPCM.removeAll(keepingCapacity: false)
        bufferedSamples.removeAll(keepingCapacity: false)
        resumeFinishWaiter()
    }
}
