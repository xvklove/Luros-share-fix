import Foundation

/// The anonymous translation endpoint DeepSeek Harness uses for the same job
/// (`dsh-experimental-translator`, Bing by default): Microsoft Edge's own
/// translator, which takes a JSON array of text and needs no key or account.
/// It answers from the mainland and from abroad alike, which is why it is
/// what a system too old for `TranslationSession` falls back to.
///
/// A request carries at most 4000 characters; the thinking text is already
/// split at its paragraphs, so each request stays well inside that.
enum BingTranslation {
    static let endpoint = URL(string: "https://edge.microsoft.com/translate/translatetext")!
    /// What one request may carry, as the endpoint's own limit.
    static let maximumCharacters = 4000
    /// The largest answer accepted, so a misbehaving endpoint cannot fill
    /// memory with a body nobody asked for.
    static let maximumResponseBytes = 1 << 20

    /// Translates `text` a paragraph at a time, reporting the translation so
    /// far after each, and whether the whole request succeeded.
    static func translate(
        _ text: String,
        to language: String,
        onChunk: @escaping (String) -> Void,
        onFinish: @escaping (Bool) -> Void,
    ) {
        Task { @MainActor in
            let target = languageCode(language)
            guard !target.isEmpty else {
                onFinish(true)
                return
            }
            let chunks = ThinkingTranslation.chunks(of: text, limit: maximumCharacters)
            var slots = chunks
            for (index, chunk) in chunks.enumerated() {
                do {
                    slots[index] = try await one(chunk, to: target)
                    onChunk(slots.joined(separator: "\n\n"))
                } catch {
                    onFinish(true)
                    return
                }
            }
            onFinish(false)
        }
    }

    /// `zh-Hans` and `zh-Hant` as the endpoint spells them; everything else
    /// the interface carries is already the code it takes.
    static func languageCode(_ tag: String) -> String {
        switch tag.lowercased() {
        case "zh", "zh-cn", "zh-sg", "zh-hans":
            return "zh-Hans"
        case "zh-tw", "zh-hk", "zh-mo", "zh-hant":
            return "zh-Hant"
        default:
            return tag
        }
    }

    static func request(for text: String, to target: String) throws -> URLRequest {
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "to", value: target),
            URLQueryItem(name: "isEnterpriseClient", value: "false"),
        ]
        guard let url = components?.url else { throw TranslationServiceError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [text])
        return request
    }

    private static func one(_ text: String, to target: String) async throws -> String {
        let (data, response) = try await URLSession.shared.data(for: request(for: text, to: target))
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count <= maximumResponseBytes
        else {
            throw TranslationServiceError.unavailable
        }
        return try parse(data)
    }

    /// `[{"translations":[{"text":"..."}]}]`, as the endpoint answers.
    static func parse(_ data: Data) throws -> String {
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let translations = rows.first?["translations"] as? [[String: Any]],
              let translated = translations.first?["text"] as? String,
              !translated.isEmpty
        else {
            throw TranslationServiceError.invalidResponse
        }
        return translated
    }
}

enum TranslationServiceError: Error {
    case unavailable
    case invalidResponse
}