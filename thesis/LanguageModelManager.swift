//
//  LanguageModelManager.swift
//  wordsmatter
//
//  Created by User451 on 1/1/26.
//

import Foundation
import FoundationModels
import Observation

/// The writing tools' way to a language model.
///
/// The same calls as before, and the same prompts (`WritingPrompts`), but each task now runs on
/// the model `ModelRouter` assigns it: Apple's on-device model unless the user chose another
/// (Ollama on this Mac, Claude, any OpenAI-compatible server). With nothing assigned, nothing
/// changes from the Apple-only version.
@available(iOS 26.0, *)
@Observable
@MainActor
class LanguageModelManager {
    static let shared = LanguageModelManager()

    let router: ModelRouter
    private let model = SystemLanguageModel.default

    // Track Apple's model's availability
    var availability: SystemLanguageModel.Availability {
        model.availability
    }

    /// Whether the writing tools can run: Apple's model is ready, or a task is assigned to
    /// another model (whose reachability is only known by asking it).
    var isAvailable: Bool {
        if case .available = availability { return true }
        return WritingTask.allCases.contains { router.assignment(for: $0) != nil }
    }

    var availabilityMessage: String {
        if case .available = availability { return "Apple Intelligence is ready" }
        if isAvailable { return "Using the models chosen in settings" }
        switch availability {
        case .available:
            return "Apple Intelligence is ready"
        case .unavailable(.deviceNotEligible):
            return "Device not eligible for Apple Intelligence"
        case .unavailable(.appleIntelligenceNotEnabled):
            return "Please enable Apple Intelligence in Settings"
        case .unavailable(.modelNotReady):
            return "Model is downloading or not ready"
        case .unavailable:
            return "Model unavailable"
        }
    }

    private init(router: ModelRouter = .shared) {
        self.router = router
    }

    /// The model for a task, checked before the draft is handed to it.
    private func model(for task: WritingTask) async throws -> any LanguageModel {
        let m = try router.model(for: task)
        if case .unavailable(let why) = await m.availability() {
            throw LanguageModelFailure.unavailable(why)
        }
        return m
    }

    private func run(_ task: WritingTask, _ prompt: Prompt) async throws -> String {
        try await model(for: task).respond(prompt)
    }

    // MARK: - Writing Assistance

    /// Improve the writing style of the given text
    func improveWriting(_ text: String) async throws -> String {
        try await run(.improve, WritingPrompts.improve(text))
    }

    /// Make text more concise
    func makeConcise(_ text: String) async throws -> String {
        try await run(.concise, WritingPrompts.concise(text))
    }

    /// Expand text with more detail
    func expandText(_ text: String) async throws -> String {
        try await run(.expand, WritingPrompts.expand(text))
    }

    /// Change the tone of the text
    func changeTone(_ text: String, to tone: WritingTone) async throws -> String {
        try await run(.tone, WritingPrompts.tone(text, tone: tone.description))
    }

    // MARK: - Content Generation

    /// Generate a summary of the text
    func summarize(_ text: String, length: SummaryLength = .medium) async throws -> String {
        try await run(.summarize, WritingPrompts.summarize(text, length: length.description))
    }

    /// Generate tags for content
    func generateTags(_ text: String, maxTags: Int = 5) async throws -> [String] {
        WritingPrompts.parseTags(try await run(.tags, WritingPrompts.tags(text, maxTags: maxTags)), maxTags: maxTags)
    }

    /// Continue writing from a prompt
    func continueWriting(from prompt: String, style: WritingStyle = .general) async throws -> String {
        try await run(.continueWriting, WritingPrompts.continueWriting(prompt, style: style.description))
    }

    // MARK: - Structured Generation

    /// Generate a draft outline based on a title and description. Apple's model fills the
    /// `@Generable` type directly; any other is asked for the same outline as JSON.
    func generateOutline(title: String, description: String) async throws -> DraftOutline {
        let m = try await model(for: .outline)
        if let apple = m as? AppleFoundationModel {
            return try await apple.respond(
                Prompt(instructions: WritingPrompts.outlineInstructions,
                       input: WritingPrompts.outlineInput(title: title, description: description)),
                generating: DraftOutline.self)
        }
        let outline = try WritingPrompts.parseOutline(
            try await m.respond(WritingPrompts.outlineJSON(title: title, description: description)))
        return DraftOutline(title: outline.title,
                            sections: outline.sections.map { OutlineSection(heading: $0.heading, description: $0.description) })
    }

    // MARK: - Streaming Support

    /// Stream writing improvements in real-time
    func streamWritingImprovement(_ text: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let m = try await model(for: .improve)
                    for try await piece in m.stream(WritingPrompts.improveStreaming(text)) {
                        continuation.yield(piece)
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

// MARK: - Supporting Types

enum LanguageModelError: LocalizedError {
    case modelUnavailable
    case generationFailed
    case invalidResponse
    
    var errorDescription: String? {
        switch self {
        case .modelUnavailable:
            return "Language model is not available"
        case .generationFailed:
            return "Failed to generate content"
        case .invalidResponse:
            return "Received invalid response from model"
        }
    }
}

enum WritingTone: String, CaseIterable {
    case professional
    case casual
    case friendly
    case formal
    case creative
    
    var description: String {
        rawValue
    }
}

enum WritingStyle: String, CaseIterable {
    case general
    case narrative
    case descriptive
    case academic
    case conversational
    
    var description: String {
        rawValue
    }
}

enum SummaryLength: String, CaseIterable {
    case short
    case medium
    case detailed
    
    var description: String {
        rawValue
    }
}

// MARK: - Generable Types

@available(iOS 26.0, *)
@Generable(description: "An outline for a writing draft")
struct DraftOutline {
    @Guide(description: "The main title of the outline")
    var title: String
    
    @Guide(description: "Main sections of the outline", .count(3...5))
    var sections: [OutlineSection]
}

@available(iOS 26.0, *)
@Generable(description: "A section in a draft outline")
struct OutlineSection {
    @Guide(description: "The section heading")
    var heading: String
    
    @Guide(description: "A brief description of what this section covers")
    var description: String
}

