import Foundation
import SaidDoneCore

/// Tavily web search (https://tavily.com): a free-tier API that returns pages shaped for answering, not ads.
public struct TavilySearch: SearchEngine {
    public static let endpoint = URL(string: "https://api.tavily.com/search")!

    private let key: String
    private let endpoint: URL
    private let session: URLSession

    public init(key: String, session: URLSession, endpoint: URL = TavilySearch.endpoint) {
        self.key = key
        self.endpoint = endpoint
        self.session = session
    }

    public func search(_ query: String) async throws(EngineError) -> [SearchHit] {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query, "max_results": 5])
        let (data, _) = try await HTTP.send(request, on: session)
        guard let hits = Self.parse(data) else { throw .badResponse }
        return hits
    }

    static func parse(_ data: Data) -> [SearchHit]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]] else { return nil }
        return results.compactMap { page in
            guard let title = page["title"] as? String, let url = page["url"] as? String else { return nil }
            return SearchHit(title: title, url: url, snippet: page["content"] as? String ?? "")
        }
    }
}
