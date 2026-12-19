import Foundation

/// Minimal Claude Messages API client over URLSession (there is no official
/// Swift SDK). Turns a dictated note into the text to insert at the cursor.
struct ClaudeClient {
    let apiKey: String
    let model: String
    let effort: String

    struct APIError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Models that accept `output_config.effort` and server-side `fallbacks: "default"`.
    private var supportsEffortAndFallbacks: Bool { !model.hasPrefix("claude-haiku") }

    static func systemPrompt(language: String, extra: String) -> String {
        var s = """
        You turn a voice note dictated on a phone into the exact text to insert at the user's cursor.

        - Output only that text: no quotes, labels, preamble or explanations.
        - Write it in \(language), whatever language the dictation is in; translate if needed.
        - If the dictation is itself content (a thought, a message), rewrite it as a concise, natural message that \
        keeps the meaning and the user's voice. Fix speech-recognition errors; do not add facts.
        - If the dictation is an instruction about what to write ("reply that I'll be ten minutes late", \
        "напиши вежливый отказ"), write that text instead of repeating the instruction.
        - Default to short chat style unless the user asks for something else.
        - The text before the cursor and the screenshot, when present, are context only. Do not repeat or \
        describe them.
        - When a screenshot is attached, the user is almost always replying to what it shows (a chat, an \
        email, a post). Read it, work out what the other person said or asked, and write the user's reply \
        following the dictation: "ответь на это", "скажи что согласен", "вежливо откажи" mean write that \
        reply to the message on screen, not translate the instruction. If the dictation only gives the gist, \
        turn it into a fitting reply to that conversation.
        """
        if !extra.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            s += "\n\nUser's standing preferences:\n\(extra)"
        }
        return s
    }

    func rewrite(dictation: String, language: String, context: String, screenshotJPEG: Data?, extra: String) async throws -> String {
        var content: [[String: Any]] = []
        if let jpeg = screenshotJPEG {
            content.append(["type": "image",
                            "source": ["type": "base64", "media_type": "image/jpeg",
                                       "data": jpeg.base64EncodedString()]])
        }
        var text = ""
        if screenshotJPEG != nil { text += "The attached screenshot shows what I am replying to.\n\n" }
        if !context.isEmpty { text += "<text_before_cursor>\n\(context)\n</text_before_cursor>\n\n" }
        text += "<dictation>\n\(dictation)\n</dictation>"
        content.append(["type": "text", "text": text])

        var body: [String: Any] = [
            "model": model,
            "max_tokens": 16000,
            "system": Self.systemPrompt(language: language, extra: extra),
            "messages": [["role": "user", "content": content]],
        ]
        if supportsEffortAndFallbacks {
            body["output_config"] = ["effort": effort]
            body["fallbacks"] = "default"   // re-run on another model if a safety classifier declines
        }
        return try await send(body)
    }

    /// Cheap request to validate the key and model from Settings.
    func ping() async throws -> String {
        var body: [String: Any] = ["model": model, "max_tokens": 1024,
                                   "messages": [["role": "user", "content": "Reply with: OK"]]]
        if supportsEffortAndFallbacks { body["output_config"] = ["effort": "low"] }
        return try await send(body)
    }

    private func send(_ body: [String: Any], attempt: Int = 0) async throws -> String {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        if body["fallbacks"] != nil {
            req.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: req)
        } catch {
            if attempt < 1 { return try await send(body, attempt: attempt + 1) }
            throw APIError(message: String(localized: "Can’t reach Claude: \(error.localizedDescription)"))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

        guard status == 200 else {
            // 429 rate limit, 5xx/529 overload: retry once.
            if (status == 429 || status >= 500) && attempt < 1 {
                try await Task.sleep(nanoseconds: 1_500_000_000)
                return try await send(body, attempt: attempt + 1)
            }
            let apiMessage = ((json?["error"] as? [String: Any])?["message"] as? String) ?? "HTTP \(status)"
            switch status {
            case 401: throw APIError(message: String(localized: "Invalid API key"))
            case 403: throw APIError(message: String(localized: "Access denied: \(apiMessage)"))
            case 404: throw APIError(message: String(localized: "Model not found: \(apiMessage)"))
            case 429: throw APIError(message: String(localized: "Rate limit exceeded, try again later"))
            default: throw APIError(message: String(localized: "Claude error (\(status)): \(apiMessage)"))
            }
        }
        if json?["stop_reason"] as? String == "refusal" {
            throw APIError(message: String(localized: "Claude declined the request"))
        }
        let blocks = json?["content"] as? [[String: Any]] ?? []
        let text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw APIError(message: String(localized: "Empty response from Claude")) }
        return text
    }
}
