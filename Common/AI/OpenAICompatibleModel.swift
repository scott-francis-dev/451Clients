//
//  OpenAICompatibleModel.swift
//  Common
//
//  Anything that speaks the OpenAI chat-completions protocol (`POST {base}/chat/completions`):
//  Ollama (`http://localhost:11434/v1`) and LM Studio (`http://localhost:1234/v1`) on this Mac,
//  and hosted services (OpenAI, OpenRouter, Groq, Together, …) by their base URL.
//
//  A base URL on this machine keeps the draft here (`leavesDevice` false); any other host —
//  including another computer on the same network — counts as leaving.
//

import Foundation

public struct OpenAICompatibleModel: LanguageModel {
    public let info: ModelInfo
    let base: URL
    let key: @Sendable () -> String?
    let session: URLSession

    /// - Parameters:
    ///   - base: up to and including the API's version path, e.g. `http://localhost:11434/v1`.
    ///   - key: read when a request is made; nil or empty sends no Authorization (Ollama needs none).
    public init(id: String, name: String, model: String, base: URL, session: URLSession = .shared,
                key: @escaping @Sendable () -> String? = { nil }) {
        info = ModelInfo(id: id, name: name, provider: .openAICompatible, model: model,
                         leavesDevice: !ModelHTTP.isLoopback(base))
        self.base = base
        self.key = key
        self.session = session
    }

    public func availability() async -> ModelAvailability {
        // Whether it answers is only known by asking; the configuration is enough to offer it.
        .available
    }

    func request(_ prompt: Prompt, stream: Bool) throws -> URLRequest {
        var req = URLRequest(url: base.appendingPathComponent("chat/completions"), timeoutInterval: stream ? 600 : 300)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = key(), !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        var messages: [[String: String]] = []
        if !prompt.instructions.isEmpty { messages.append(["role": "system", "content": prompt.instructions]) }
        messages.append(["role": "user", "content": prompt.input])
        var body: [String: Any] = ["model": info.model ?? "", "messages": messages, "stream": stream]
        if let max = prompt.maxTokens { body["max_tokens"] = max }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }

    static func message(_ data: Data) -> String? {
        struct E: Decodable { struct Inner: Decodable { let message: String? }; let error: Inner? }
        return (try? JSONDecoder().decode(E.self, from: data))?.error?.message
    }

    public func respond(_ prompt: Prompt) async throws -> String {
        struct Response: Decodable {
            struct Choice: Decodable { struct Message: Decodable { let content: String? }; let message: Message }
            let choices: [Choice]
        }
        let data = try await ModelHTTP.send(try request(prompt, stream: false), session: session, message: Self.message)
        guard let r = try? JSONDecoder().decode(Response.self, from: data), let first = r.choices.first else {
            throw LanguageModelFailure.malformed("not a chat-completions response")
        }
        return first.message.content ?? ""
    }

    public func stream(_ prompt: Prompt) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let lines = try await ModelHTTP.lines(try request(prompt, stream: true), session: session,
                                                          message: Self.message)
                    for try await line in lines {
                        guard let json = ModelHTTP.eventData(line) else { continue }
                        if json == "[DONE]" { break }
                        struct Chunk: Decodable {
                            struct Choice: Decodable { struct Delta: Decodable { let content: String? }; let delta: Delta? }
                            let choices: [Choice]?
                            struct Inner: Decodable { let message: String? }
                            let error: Inner?
                        }
                        guard let chunk = try? JSONDecoder().decode(Chunk.self, from: Data(json.utf8)) else { continue }
                        if let e = chunk.error { throw LanguageModelFailure.rejected(status: 0, message: e.message ?? "stream error") }
                        if let t = chunk.choices?.first?.delta?.content, !t.isEmpty { continuation.yield(t) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
