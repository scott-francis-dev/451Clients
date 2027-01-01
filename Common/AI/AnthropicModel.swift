//
//  AnthropicModel.swift
//  Common
//
//  Claude, over Anthropic's Messages API (`POST /v1/messages`), by raw HTTP: there is no official
//  Swift SDK. Headers and shapes follow the API reference for version `2026-10-21`.
//
//  - Default model `claude-opus-5-5`; the user's configuration can name another.
//  - Thinking is left to the model (adaptive, on by default on current models, and hidden unless
//    asked for); only the answer's text blocks are read. Depth is `output_config.effort`,
//    set explicitly (the default on Opus 5.5 is `medium`).
//  - Refusals: a `refusal` stop reason throws `.refused`. Server-side fallbacks are on by
//    default (`fallbacks: "default"`, beta `server-side-fallback-2026-07-01`), so a declined
//    request is re-run on a fallback model inside the same call; `useFallbacks: false` turns
//    that off.
//  - No `temperature` or other sampling parameters: the 2026-10-21 API refuses them.
//

import Foundation

public struct AnthropicModel: LanguageModel {
    public static let defaultModel = "claude-opus-5-5"
    public static let apiVersion = "2026-10-21"
    public static let fallbackBeta = "server-side-fallback-2026-07-01"

    public let info: ModelInfo
    let base: URL
    let key: @Sendable () -> String?
    let effort: String?
    let useFallbacks: Bool
    let session: URLSession

    /// - Parameters:
    ///   - key: read when a request is made (the Keychain), never kept in the configuration.
    ///   - effort: `low` … `max`; nil sends none and takes the model's default.
    public init(id: String, name: String = "Claude", model: String = AnthropicModel.defaultModel,
                base: URL = URL(string: "https://api.anthropic.com")!, effort: String? = "medium",
                useFallbacks: Bool = true, session: URLSession = .shared, key: @escaping @Sendable () -> String?) {
        info = ModelInfo(id: id, name: name, provider: .anthropic, model: model, leavesDevice: !ModelHTTP.isLoopback(base))
        self.base = base
        self.key = key
        self.effort = effort
        self.useFallbacks = useFallbacks
        self.session = session
    }

    public func availability() async -> ModelAvailability {
        key()?.isEmpty == false ? .available : .unavailable("no API key stored for \(info.name)")
    }

    func request(_ prompt: Prompt, stream: Bool) throws -> URLRequest {
        guard let key = key(), !key.isEmpty else { throw LanguageModelFailure.missingKey(info.name) }
        var req = URLRequest(url: base.appendingPathComponent("v1/messages"), timeoutInterval: stream ? 600 : 300)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        if useFallbacks { req.setValue(Self.fallbackBeta, forHTTPHeaderField: "anthropic-beta") }
        var body: [String: Any] = [
            "model": info.model ?? Self.defaultModel,
            // Room to finish: a streamed answer has no HTTP timeout to fear.
            "max_tokens": prompt.maxTokens ?? (stream ? 64_000 : 16_000),
            "messages": [["role": "user", "content": prompt.input]],
        ]
        if !prompt.instructions.isEmpty { body["system"] = prompt.instructions }
        if let effort { body["output_config"] = ["effort": effort] }
        if useFallbacks { body["fallbacks"] = "default" }
        if stream { body["stream"] = true }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }

    static func message(_ data: Data) -> String? {
        struct E: Decodable { struct Inner: Decodable { let type: String?; let message: String? }; let error: Inner? }
        return (try? JSONDecoder().decode(E.self, from: data))?.error.flatMap { e in
            [e.type, e.message].compactMap { $0 }.joined(separator: ": ")
        }
    }

    struct StopDetails: Decodable { let category: String? }

    public func respond(_ prompt: Prompt) async throws -> String {
        struct Response: Decodable {
            struct Block: Decodable { let type: String; let text: String? }
            let content: [Block]
            let stop_reason: String?
            let stop_details: StopDetails?
        }
        let data = try await ModelHTTP.send(try request(prompt, stream: false), session: session, message: Self.message)
        guard let r = try? JSONDecoder().decode(Response.self, from: data) else {
            throw LanguageModelFailure.malformed("not a Messages API response")
        }
        // Check the stop reason before reading content.
        if r.stop_reason == "refusal" { throw LanguageModelFailure.refused(category: r.stop_details?.category) }
        return r.content.filter { $0.type == "text" }.compactMap(\.text).joined()
    }

    public func stream(_ prompt: Prompt) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let lines = try await ModelHTTP.lines(try request(prompt, stream: true), session: session,
                                                          message: Self.message)
                    for try await line in lines {
                        guard let json = ModelHTTP.eventData(line),
                              let event = try? JSONDecoder().decode(Event.self, from: Data(json.utf8)) else { continue }
                        switch event.type {
                        case "content_block_delta":
                            // Only the answer: thinking and other blocks are not the author's text.
                            if event.delta?.type == "text_delta", let t = event.delta?.text, !t.isEmpty {
                                continuation.yield(t)
                            }
                        case "message_delta":
                            if event.delta?.stop_reason == "refusal" {
                                throw LanguageModelFailure.refused(category: event.delta?.stop_details?.category)
                            }
                        case "error":
                            throw LanguageModelFailure.rejected(
                                status: 0, message: [event.error?.type, event.error?.message].compactMap { $0 }.joined(separator: ": "))
                        case "message_stop":
                            continuation.finish()
                            return
                        default:
                            continue
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    struct Event: Decodable {
        struct Delta: Decodable {
            let type: String?
            let text: String?
            let stop_reason: String?
            let stop_details: StopDetails?
        }
        struct Failure: Decodable { let type: String?; let message: String? }
        let type: String
        let delta: Delta?
        let error: Failure?
    }
}
