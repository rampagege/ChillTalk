import Foundation

/// One JSON chat completion for the history scan (see SuggestionStore), against an
/// OpenAI-compatible endpoint: DashScope, OpenRouter or OpenAI. Foundation only, so the scan
/// can be tried on real history outside the app.
enum HistoryScanClient {
    struct Configuration {
        let endpoint: URL
        let apiKey: String
        let model: String
        /// Provider-specific fields, e.g. `enable_thinking: false` or `reasoning_effort: "low"`.
        var extraBody: [String: Any] = [:]
        /// OpenAI reasoning models take `max_completion_tokens` and only the default temperature.
        var isOpenAIReasoningModel = false
    }

    enum ScanError: LocalizedError {
        case network(String)
        case api(String)
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .network(let message): return String(localized: "网络错误：\(message)")
            case .api(let message): return String(localized: "API 错误：\(message)")
            case .invalidResponse: return String(localized: "服务返回了无法解析的响应")
            }
        }
    }

    /// A batch of 20 is a few hundred tokens out; reasoning models may think for a while first.
    static let timeout: TimeInterval = 90
    /// Room for reasoning plus a few dozen suggestions.
    static let maxOutputTokens = 4000

    static func body(_ config: Configuration, system: String, user: String) -> [String: Any] {
        var body: [String: Any] = [
            "model": config.model,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
            "response_format": ["type": "json_object"],
        ]
        if config.isOpenAIReasoningModel {
            body["max_completion_tokens"] = maxOutputTokens
        } else {
            body["max_tokens"] = maxOutputTokens
            body["temperature"] = 0
        }
        body.merge(config.extraBody) { _, provider in provider }
        return body
    }

    /// `completion` runs on the main queue with the message content.
    static func complete(_ config: Configuration, system: String, user: String,
                         completion: @escaping (Result<String, Error>) -> Void) {
        var request = URLRequest(url: config.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body(config, system: system, user: user))
        URLSession.shared.dataTask(with: request) { data, response, error in
            let result = parse(data: data, response: response, error: error)
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    static func parse(data: Data?, response: URLResponse?, error: Error?) -> Result<String, Error> {
        if let error { return .failure(ScanError.network(error.localizedDescription)) }
        let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let message = (json?["error"] as? [String: Any])?["message"] as? String
        guard (200..<300).contains(status), message == nil else {
            return .failure(ScanError.api("HTTP \(status)" + (message.map { ": \($0)" } ?? "")))
        }
        // A truncated answer is cut-off JSON.
        guard let choice = (json?["choices"] as? [[String: Any]])?.first,
              choice["finish_reason"] as? String != "length",
              let content = (choice["message"] as? [String: Any])?["content"] as? String else {
            return .failure(ScanError.invalidResponse)
        }
        return .success(content)
    }
}
