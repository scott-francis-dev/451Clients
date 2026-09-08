// SearchConceptRerankTests.swift
//
// Covers the client half of the "profile stays on the device" design: the server attaches
// concept keys to each hit, and the ranking that depends on the reader happens here.
//
// The fixtures below are verbatim bytes from the running explore server (`:8883`) on
// 2026-09-08, not hand-written JSON. That distinction has cost this project twice already:
// a test that mints its own payload passes against a payload the server never sends.

import Testing
import Foundation
@testable import thesis

// @MainActor because the thesis module's types carry main-actor-isolated `Decodable`
// conformances; decoding from a nonisolated context is a warning today and an error under the
// Swift 6 language mode. That isolation is the app's, not this suite's — worth revisiting there.
@MainActor
struct SearchConceptRerankTests {

    /// Captured from `GET /api/search/local?q=philosophy&limit=2&withConcepts=1`.
    static let withConcepts = """
    {"limit":2,"query":"philosophy","offset":0,"total":3323,"hits":[\
    {"combinedScore":-4.098800467661774,"ftsScore":-4.098800467661774,"supersedes":[],\
    "documentID":"did:451:7be47865-79a2-4b3a-8372-cafa89c7c527","citationCount":0,\
    "concepts":["unresolved:Culture.Philosophy_and_religion","wd:Q596284"],\
    "title":"Metaphilosophy","contextBoost":0},\
    {"combinedScore":-4.064406207121149,"ftsScore":-4.064406207121149,"supersedes":[],\
    "documentID":"did:451:044f9374-7092-4305-99f8-4183a71422ff","citationCount":0,\
    "concepts":["unresolved:Culture.Philosophy_and_religion",\
    "unresolved:History_and_Society.Politics_and_government","wd:Q179805"],\
    "title":"Political philosophy","contextBoost":0}],"hasMore":true}
    """

    /// Captured from the same query *without* `withConcepts`. Note `concepts` is absent
    /// from the object entirely — the server omits the key rather than sending null, which
    /// is why `LocalSearchHit.concepts` has to be optional rather than defaulted.
    static let withoutConcepts = """
    {"hits":[{"supersedes":[],"documentID":"did:451:7be47865-79a2-4b3a-8372-cafa89c7c527",\
    "combinedScore":-4.098800467661774,"title":"Metaphilosophy","ftsScore":-4.098800467661774,\
    "contextBoost":0,"citationCount":0}],"limit":1,"hasMore":true,"query":"philosophy",\
    "offset":0,"total":3323}
    """

    private func decode(_ json: String) throws -> LocalSearchResponse {
        try JSONDecoder().decode(LocalSearchResponse.self, from: Data(json.utf8))
    }

    @Test func decodesConceptKeysFromRealResponse() throws {
        let response = try decode(Self.withConcepts)
        #expect(response.hits.count == 2)
        // Both key namespaces the index actually emits must survive the round trip.
        #expect(response.hits[0].concepts == [
            "unresolved:Culture.Philosophy_and_religion",
            "wd:Q596284",
        ])
        #expect(response.hits[1].concepts?.contains("wd:Q179805") == true)
    }

    @Test func decodesWhenConceptsAreAbsent() throws {
        // The default path must not break just because it did not ask for concepts. The
        // server also sends `supersedes`, which the client models do not declare at all;
        // this asserts that the unknown key is ignored rather than fatal.
        let response = try decode(Self.withoutConcepts)
        #expect(response.hits.count == 1)
        #expect(response.hits[0].concepts == nil)
    }

    @Test func contextBoostIsDeadOnArrival() throws {
        // The server stopped ranking by reader context. If this ever comes back non-zero,
        // personalisation has quietly moved back to the server side.
        let response = try decode(Self.withConcepts)
        #expect(response.hits.allSatisfy { $0.contextBoost == 0 })
    }

    @Test func profileReordersHitsTheServerRankedTheOtherWay() throws {
        let response = try decode(Self.withConcepts)
        let weights = RankingWeights.default

        // With no profile the blend must agree with the server, which returns hits in
        // ascending ftsScore order — Metaphilosophy (-4.0988) is the better match.
        let unranked = response.hits
            .map { (hit: $0, score: weights.score($0, against: nil)) }
            .sorted { $0.score > $1.score }
        #expect(unranked.first?.hit.title == "Metaphilosophy")

        // A reader who cares about politics should see the order flip — decided here, with
        // nothing about that interest having been sent anywhere.
        let profile = ConceptProfile(weights: [
            "unresolved:History_and_Society.Politics_and_government": 1.0,
            "wd:Q179805": 1.0,
        ])
        let ranked = response.hits
            .map { (hit: $0, score: weights.score($0, against: profile)) }
            .sorted { $0.score > $1.score }
        #expect(ranked.first?.hit.title == "Political philosophy")
    }

    @Test func profileIsInertWhenTheHitCarriesNoConcepts() throws {
        // Guards the off-by-default path: a profile must not change scores when the request
        // never asked for concepts, otherwise ranking silently depends on a flag.
        let response = try decode(Self.withoutConcepts)
        let hit = response.hits[0]
        let profile = ConceptProfile(weights: ["wd:Q596284": 100.0])
        #expect(RankingWeights.default.score(hit, against: profile)
                == RankingWeights.default.score(hit, against: nil))
    }

    @Test func betterFtsMatchOutranksWorseOne() throws {
        // Regression guard on the sign convention. FTS5 bm25() is negative-and-lower-is-better,
        // and the blend sorts descending, so a positive weight applied to the raw score ranks
        // the *worst* match first. That is what the code did before this suite existed; with a
        // corpus of citationCount 0 the fts term is the only live one, so the whole re-rank was
        // inverted. Fixture titles are the server's own top two for "philosophy".
        let hits = try decode(Self.withConcepts).hits
        let metaphilosophy = hits[0]     // ftsScore -4.0988, the better match
        let politicalPhilosophy = hits[1] // ftsScore -4.0644
        let weights = RankingWeights(fts: 1.0, citation: 0, context: 0)
        #expect(weights.score(metaphilosophy, against: nil)
                > weights.score(politicalPhilosophy, against: nil))
    }

    @Test func affinityDoesNotSimplyRewardLongConceptLists() {
        // sqrt-normalised, so breadth helps sub-linearly. A document tagged with six things
        // the reader likes should beat one tagged with a single such thing, but not 6×.
        let profile = ConceptProfile(weights: [
            "a": 1, "b": 1, "c": 1, "d": 1, "e": 1, "f": 1,
        ])
        let narrow = profile.affinity(for: ["a"])
        let broad = profile.affinity(for: ["a", "b", "c", "d", "e", "f"])
        #expect(broad > narrow)
        #expect(broad < narrow * 6)
    }

    @Test func unknownConceptsNeitherHelpNorPenalise() {
        let profile = ConceptProfile(weights: ["wd:Q596284": 2.0])
        // Padding a document with concepts the reader has no opinion about should not be a
        // way to inflate its affinity, but it should not zero it out either.
        #expect(profile.affinity(for: ["wd:Q596284"]) > 0)
        #expect(profile.affinity(for: ["wd:Q000001"]) == 0)
        #expect(profile.affinity(for: []) == 0)
    }

    @Test func reinforceAccumulates() {
        var profile = ConceptProfile()
        #expect(profile.isEmpty)
        profile.reinforce(["wd:Q596284", "wd:Q179805"])
        profile.reinforce(["wd:Q596284"])
        #expect(profile.weights["wd:Q596284"] == 2.0)
        #expect(profile.weights["wd:Q179805"] == 1.0)
    }
}
