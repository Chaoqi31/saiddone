import Foundation
import SaidDoneCore

/// Volcengine (Doubao) large-model file recognition, "flash" tier: one synchronous request per recording.
struct VolcengineTranscriber: Transcriber {
    static let flash = URL(string: "https://openspeech.bytedance.com/api/v3/auc/bigmodel/recognize/flash")!
    static let resource = "volc.bigasr.auc_turbo"

    /// Empty for consoles that issue a single API key.
    let appID: String
    let key: String
    let session: URLSession
    var endpoint = VolcengineTranscriber.flash
    var retryDelay: @Sendable (Int) -> Duration = { attempt in .milliseconds(300 * attempt * attempt) }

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
