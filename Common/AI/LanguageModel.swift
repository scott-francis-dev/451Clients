//
//  LanguageModel.swift
//  Common
//
//  One shape for every language model the apps can use: Apple's on-device model, anything that
//  speaks the OpenAI chat-completions protocol (Ollama and LM Studio on this machine, OpenAI,
//  OpenRouter and most hosted models), and Claude through Anthropic's Messages API.
//
//  Three parts, kept apart on purpose:
//
//    - a `LanguageModel` is a transport: prompt in, text out, streamed or not. It knows nothing
//      about writing.
//    - a `WritingTask` is a job the app does (improve, summarise, the note on a search result):
//      its prompt, written once, whichever model runs it.
//    - `ModelRouter` decides which model runs which task, from the user's settings.
//
//  ── The draft is the author's ──────────────────────────────────────────────────────────────
//
//  Every task sends the author's prose. A model that `leavesDevice` gets a task only when the
//  user assigned it to that task; the default for every task is the on-device model, and a
//  remote model that fails does not quietly fall back to another remote one. The same rule the
//  research index follows (`IndexCapabilities.isRemote`).
//

import Foundation

/// What the model is asked: standing instructions and the text for this turn.
public struct Prompt: Sendable, Equatable {
    public var instructions: String
    public var input: String
    /// An upper bound on the answer; nil leaves it to the adapter.
    public var maxTokens: Int?

    public init(instructions: String, input: String, maxTokens: Int? = nil) {
        self.instructions = instructions
        self.input = input
        self.maxTokens = maxTokens
    }
}

/// What a face needs to know about a model before sending it a draft.
public struct ModelInfo: Sendable, Equatable {
    public enum Provider: String, Codable, Sendable, CaseIterable {
        /// Apple Foundation Models, on this device.
        case apple
        /// The OpenAI chat-completions protocol, wherever it's served.
        case openAICompatible
        /// Anthropic's Messages API.
        case anthropic
    }

    /// The configuration's id, stable across launches.
    public let id: String
    public let name: String
    public let provider: Provider
    /// The provider's model name (`claude-opus-5-5`, `llama3.1`); nil for Apple's.
    public let model: String?
    /// True when the prompt — the author's text — goes to another machine.
    public let leavesDevice: Bool

    public init(id: String, name: String, provider: Provider, model: String?, leavesDevice: Bool) {
        self.id = id
        self.name = name
        self.provider = provider
        self.model = model
        self.leavesDevice = leavesDevice
    }
}

public enum ModelAvailability: Sendable, Equatable {
    case available
    case unavailable(String)

    public var isAvailable: Bool { self == .available }
}

public enum LanguageModelFailure: Error, Sendable, Equatable, LocalizedError {
    case unavailable(String)
    /// No API key stored for a provider that needs one.
    case missingKey(String)
    /// The provider answered with an error.
    case rejected(status: Int, message: String)
    /// The model declined (Claude's `refusal` stop reason); `category` when it said why.
    case refused(category: String?)
    /// An answer that doesn't have the expected shape.
    case malformed(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let why): return "The language model isn't available: \(why)"
        case .missingKey(let name): return "No API key is stored for \(name)."
        case .rejected(let status, let message): return "The model's server answered \(status): \(message)"
        case .refused(let category): return "The model declined this request" + (category.map { " (\($0))" } ?? "") + "."
        case .malformed(let what): return "The model's answer wasn't readable: \(what)"
        }
    }
}

public protocol LanguageModel: Sendable {
    var info: ModelInfo { get }
    func availability() async -> ModelAvailability
    /// The whole answer.
    func respond(_ prompt: Prompt) async throws -> String
    /// The answer as it's written: each element is the text added since the last.
    func stream(_ prompt: Prompt) -> AsyncThrowingStream<String, Error>
}

/// The jobs the apps give a model. Each one's prompt lives here, written once.
public enum WritingTask: String, CaseIterable, Codable, Sendable {
    case improve
    case concise
    case expand
    case tone
    case summarize
    case tags
    case continueWriting
    case outline
    /// One line on how a search result relates to the paragraph being written (`ResultAnnotator`).
    case resultNote

    /// Runs often, on every pause: a remote model here is a stream of the draft leaving the
    /// device. Settings should say so when one is assigned.
    public var runsWhileTyping: Bool { self == .resultNote }
}

/// The prompts, unchanged from the ones thesis sent Apple's model directly.
public enum WritingPrompts {
    public static func improve(_ text: String) -> Prompt {
        Prompt(instructions: """
        You are a helpful writing assistant.
        Improve the writing style, grammar, and clarity of the text.
        Maintain the original meaning and tone.
        Keep the length similar to the original.
        Return only the improved text without explanations.
        """, input: "Improve this text: \(text)")
    }

    /// The streaming variant's instructions, as they were.
    public static func improveStreaming(_ text: String) -> Prompt {
        Prompt(instructions: """
        You are a helpful writing assistant.
        Improve the writing style, grammar, and clarity of the text.
        Maintain the original meaning and tone.
        """, input: "Improve this text: \(text)")
    }

    public static func concise(_ text: String) -> Prompt {
        Prompt(instructions: """
        You are a writing assistant that specializes in concise writing.
        Make the text shorter while preserving key information.
        Remove redundancy and unnecessary words.
        Return only the concise version without explanations.
        """, input: text)
    }

    public static func expand(_ text: String) -> Prompt {
        Prompt(instructions: """
        You are a writing assistant that helps elaborate on ideas.
        Expand the text with relevant details and examples.
        Maintain the original tone and style.
        Return only the expanded text without explanations.
        """, input: "Expand this text: \(text)")
    }

    public static func tone(_ text: String, tone: String) -> Prompt {
        Prompt(instructions: """
        You are a writing assistant that adjusts writing tone.
        Rewrite the text in a \(tone) tone.
        Maintain the core meaning and information.
        Return only the rewritten text without explanations.
        """, input: text)
    }

    public static func summarize(_ text: String, length: String) -> Prompt {
        Prompt(instructions: """
        You are a summarization assistant.
        Create a \(length) summary of the text.
        Focus on the main ideas and key points.
        Return only the summary without explanations.
        """, input: text)
    }

    public static func tags(_ text: String, maxTags: Int) -> Prompt {
        Prompt(instructions: """
        You are a content tagging assistant.
        Generate up to \(maxTags) relevant tags for the text.
        Tags should be concise and descriptive.
        Return only the tags, separated by commas.
        """, input: text)
    }

    public static func parseTags(_ answer: String, maxTags: Int) -> [String] {
        Array(answer.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(maxTags))
    }

    public static func continueWriting(_ text: String, style: String) -> Prompt {
        Prompt(instructions: """
        You are a creative writing assistant.
        Continue the writing in a \(style) style.
        Match the tone and style of the existing text.
        Write 2-3 sentences to continue the narrative.
        Return only the continuation without explanations.
        """, input: "Continue this: \(text)")
    }

    public static let outlineInstructions = """
    You are an outline generation assistant.
    Create a clear, logical outline for the given topic.
    Include 3-5 main sections with brief descriptions.
    """

    public static func outlineInput(title: String, description: String) -> String {
        "Create an outline for: '\(title)'. Description: \(description)"
    }

    /// For models without Apple's guided generation: the same outline, asked for as JSON.
    public static func outlineJSON(title: String, description: String) -> Prompt {
        Prompt(instructions: outlineInstructions + """

        Answer with JSON only, no other text, in exactly this shape:
        {"title": "...", "sections": [{"heading": "...", "description": "..."}]}
        """, input: outlineInput(title: title, description: description))
    }

    public struct Outline: Codable, Sendable, Equatable {
        public struct Section: Codable, Sendable, Equatable {
            public let heading: String
            public let description: String
        }
        public let title: String
        public let sections: [Section]
    }

    /// The outline out of an answer, tolerating a code fence or words around the JSON.
    public static func parseOutline(_ answer: String) throws -> Outline {
        guard let start = answer.firstIndex(of: "{"), let end = answer.lastIndex(of: "}"), start < end,
              let outline = try? JSONDecoder().decode(Outline.self, from: Data(answer[start...end].utf8)),
              !outline.sections.isEmpty
        else { throw LanguageModelFailure.malformed("no outline JSON in the answer") }
        return outline
    }

    public static func resultNote(claim: String, paragraph: String) -> Prompt {
        Prompt(instructions: """
        You relate a paper to the paragraph someone is writing.
        In one sentence of at most 25 words, say how the paper's claim bears on the paragraph:
        supports it, contradicts it, extends it, or offers a method for it.
        Return only the sentence.
        """, input: "Paragraph:\n\(paragraph)\n\nPaper's claim:\n\(claim)", maxTokens: 120)
    }
}
