//
//  AppleFoundationModel.swift
//  Common
//
//  Apple's on-device model (Foundation Models): the default for every task, because nothing
//  leaves the device and nothing is paid for.
//

import Foundation

#if canImport(FoundationModels)
import FoundationModels

@available(iOS 26.0, macOS 26.0, *)
public struct AppleFoundationModel: LanguageModel {
    public static let id = "apple"
    public let info = ModelInfo(id: AppleFoundationModel.id, name: "Apple Intelligence (on this device)",
                                provider: .apple, model: nil, leavesDevice: false)

    public init() {}

    public func availability() async -> ModelAvailability {
        switch SystemLanguageModel.default.availability {
        case .available: return .available
        case .unavailable(.deviceNotEligible): return .unavailable("this device isn't eligible for Apple Intelligence")
        case .unavailable(.appleIntelligenceNotEnabled): return .unavailable("Apple Intelligence is off in Settings")
        case .unavailable(.modelNotReady): return .unavailable("the model is downloading or not ready")
        case .unavailable: return .unavailable("the model is unavailable")
        }
    }

    func checked() async throws {
        if case .unavailable(let why) = await availability() { throw LanguageModelFailure.unavailable(why) }
    }

    public func respond(_ prompt: Prompt) async throws -> String {
        try await checked()
        let session = LanguageModelSession(instructions: prompt.instructions)
        let options = prompt.maxTokens.map { GenerationOptions(maximumResponseTokens: $0) } ?? GenerationOptions()
        return try await session.respond(to: prompt.input, options: options).content
    }

    /// Guided generation (`@Generable`), which only this model has.
    public func respond<T: Generable>(_ prompt: Prompt, generating type: T.Type) async throws -> T {
        try await checked()
        let session = LanguageModelSession(instructions: prompt.instructions)
        return try await session.respond(to: prompt.input, generating: type).content
    }

    public func stream(_ prompt: Prompt) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await checked()
                    let session = LanguageModelSession(instructions: prompt.instructions)
                    // Snapshots of the whole answer so far; yield what each one adds.
                    var sent = ""
                    for try await partial in session.streamResponse(to: prompt.input) {
                        let content = partial.content
                        if content.isEmpty { continue }
                        if content.hasPrefix(sent) {
                            continuation.yield(String(content.dropFirst(sent.count)))
                        } else {
                            // The model revised earlier text: send the whole of it again.
                            continuation.yield(content)
                        }
                        sent = content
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
#endif
