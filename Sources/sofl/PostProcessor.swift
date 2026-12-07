import Foundation

enum PostProcessMode {
    case normalize
    case translate
    case prettify
}

class PostProcessor {
    let config: PostProcessConfig

    private let anthropicSession: URLSession

    init(config: PostProcessConfig) {
        self.config = config
        let conf = URLSessionConfiguration.ephemeral
        conf.timeoutIntervalForRequest = config.prettifyTimeout
        conf.timeoutIntervalForResource = config.prettifyTimeout
        self.anthropicSession = URLSession(configuration: conf)
    }

    func process(_ text: String, mode: PostProcessMode) async throws -> String {
        switch mode {
        case .normalize:
            return try await processOllama(text, mode: mode)
        case .translate:
            if !config.openaiApiKey.isEmpty {
                return try await processOpenAI(text)
            }
            return try await processOllama(text, mode: mode)
        case .prettify:
            return try await processAnthropic(text)
        }
    }

    private func processAnthropic(_ text: String) async throws -> String {
        guard let apiKey = Self.anthropicKey() else {
            print("Prettify: no key in Keychain (service \(Self.keychainService)), pasting raw text.")
            throw PostProcessError.missingKey
        }
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")

        // Low effort: a cleanup barely needs thinking and has to land within the timeout.
        let body: [String: Any] = [
            "model": config.anthropicModel,
            "max_tokens": 4096,
            "output_config": ["effort": "low"],
            "system": config.prettifyPrompt,
            "messages": [
                ["role": "user", "content": "<transcript>\n\(text)\n</transcript>"]
            ]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await anthropicSession.data(for: request)

        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            print("Anthropic error \(statusCode): \(String(data: data, encoding: .utf8) ?? "")")
            throw PostProcessError.httpError
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]] else {
            throw PostProcessError.invalidResponse
        }
        let stopReason = json["stop_reason"] as? String ?? ""
        guard stopReason == "end_turn" else {
            print("Anthropic stop_reason \(stopReason), pasting raw text.")
            throw PostProcessError.invalidResponse
        }

        let result = content
            .filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }
            .joined()
            .replacingOccurrences(of: "<transcript>", with: "")
            .replacingOccurrences(of: "</transcript>", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? text : result
    }

    static let keychainService = "souffleur-anthropic"

    /// Read through /usr/bin/security: an item added with `security add-generic-password`
    /// trusts that tool, so the daemon reads it without a Keychain prompt whatever its own path.
    /// Not cached, so a key added later works without a restart.
    static func anthropicKey() -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        proc.arguments = ["find-generic-password", "-s", keychainService, "-w"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        let key = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return key.isEmpty ? nil : key
    }

    private func processOpenAI(_ text: String) async throws -> String {
        let url = URL(string: "https://api.openai.com/v1/chat/completions")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.openaiApiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = config.timeout

        let systemPrompt = config.translatePrompt

        let body: [String: Any] = [
            "model": config.openaiModel,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": text]
            ],
            "temperature": 0.1,
            "max_tokens": 1024
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = String(data: data, encoding: .utf8) ?? ""
            print("OpenAI error \(statusCode): \(body)")
            throw PostProcessError.httpError
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw PostProcessError.invalidResponse
        }

        let cleaned = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? text : cleaned
    }

    private func processOllama(_ text: String, mode: PostProcessMode) async throws -> String {
        let url = URL(string: "\(config.ollamaUrl)/api/generate")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = config.timeout

        let basePrompt: String
        switch mode {
        case .normalize:
            basePrompt = config.normalizePrompt
        case .translate:
            basePrompt = config.translatePrompt
        case .prettify:
            basePrompt = config.prettifyPrompt
        }
        let prompt = "\(basePrompt)\n\n\(text)"

        let body: [String: Any] = [
            "model": config.model,
            "prompt": prompt,
            "stream": false,
            "options": ["temperature": 0.1, "num_predict": 512]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw PostProcessError.httpError
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = json["response"] as? String else {
            throw PostProcessError.invalidResponse
        }

        let cleaned = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? text : cleaned
    }
}

enum PostProcessError: Error {
    case httpError
    case invalidResponse
    case missingKey
}
