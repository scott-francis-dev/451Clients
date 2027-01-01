//
//  ModelResultAnnotator.swift
//  Common
//
//  `ResultAnnotator` on whichever model `ModelRouter` assigns `.resultNote` — on-device unless the
//  user chose otherwise. It runs after a typing pause over at most three results, so each note is
//  cached by result and paragraph: a result that comes back for the same paragraph costs nothing.
//

import Foundation

public actor ModelResultAnnotator: ResultAnnotator {
    let router: ModelRouter
    private var cache: [String: String] = [:]
    private var order: [String] = []
    static let cacheLimit = 200

    public init(router: ModelRouter = .shared) {
        self.router = router
    }

    public func note(for result: IndexResult, inContextOf paragraph: String) async throws -> String {
        let key = result.id.did + "\u{1F}" + paragraph
        if let hit = cache[key] { return hit }
        // The claim is the paper's own sentence; without one the title is all there is.
        let claim = result.claim?.text ?? result.title
        let model = try router.model(for: .resultNote)
        if case .unavailable(let why) = await model.availability() { throw LanguageModelFailure.unavailable(why) }
        let note = try await model.respond(WritingPrompts.resultNote(claim: claim, paragraph: paragraph))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        cache[key] = note
        order.append(key)
        if order.count > Self.cacheLimit { cache[order.removeFirst()] = nil }
        return note
    }
}
