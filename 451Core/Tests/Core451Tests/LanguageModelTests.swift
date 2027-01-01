import Foundation
import XCTest
@testable import Core451

/// A model that answers from a closure and counts its calls.
final class StubModel: LanguageModel, @unchecked Sendable {
    let info: ModelInfo
    var answer: (Prompt) -> String
    private(set) var prompts: [Prompt] = []
    var available = ModelAvailability.available
    init(id: String = "stub", leavesDevice: Bool = false, answer: @escaping (Prompt) -> String = { _ in "ok" }) {
        info = ModelInfo(id: id, name: id, provider: .apple, model: nil, leavesDevice: leavesDevice)
        self.answer = answer
    }
    func availability() async -> ModelAvailability { available }
    func respond(_ prompt: Prompt) async throws -> String { prompts.append(prompt); return answer(prompt) }
    func stream(_ prompt: Prompt) -> AsyncThrowingStream<String, Error> {
        let a = answer(prompt)
        return AsyncThrowingStream { $0.yield(a); $0.finish() }
    }
}

final class MemoryKeys: ModelKeyStore, @unchecked Sendable {
    var keys: [String: String] = [:]
    func key(for id: String) -> String? { keys[id] }
    func setKey(_ key: String?, for id: String) throws { keys[id] = key }
}

private func reply(_ req: URLRequest, _ status: Int = 200, _ body: String, headers: [String: String] = [:]) -> (HTTPURLResponse, Data) {
    (HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: "HTTP/1.1",
                     headerFields: ["Content-Type": "application/json"].merging(headers) { $1 })!, Data(body.utf8))
}

private func json(_ req: URLRequest) -> [String: Any] {
    try! JSONSerialization.jsonObject(with: MockURLProtocol.body(of: req)!) as! [String: Any]
}

final class AnthropicModelTests: XCTestCase {
    override func setUp() { super.setUp(); MockURLProtocol.reset() }
    override func tearDown() { MockURLProtocol.reset(); super.tearDown() }

    func claude(key: String? = "sk-test", effort: String? = "medium") -> AnthropicModel {
        AnthropicModel(id: "c", effort: effort, session: MockURLProtocol.makeSession(), key: { key })
    }

    func testTheRequestIsTheMessagesAPIs() async throws {
        MockURLProtocol.handler = { req in reply(req, 200, #"""
        {"id":"msg_1","type":"message","role":"assistant","model":"claude-opus-5-5","stop_reason":"end_turn",
         "content":[{"type":"thinking","thinking":""},{"type":"text","text":"Better "},{"type":"text","text":"prose."}]}
        """#) }
        let out = try await claude().respond(Prompt(instructions: "Be brief.", input: "my draft"))
        XCTAssertEqual(out, "Better prose.")

        let req = try XCTUnwrap(MockURLProtocol.recorded.first)
        XCTAssertEqual(req.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-api-key"), "sk-test")
        XCTAssertEqual(req.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
        XCTAssertEqual(req.value(forHTTPHeaderField: "anthropic-beta"), "server-side-fallback-2026-07-01")
        let body = json(req)
        XCTAssertEqual(body["model"] as? String, "claude-opus-5-5")
        XCTAssertEqual(body["max_tokens"] as? Int, 16_000)
        XCTAssertEqual(body["system"] as? String, "Be brief.")
        XCTAssertEqual(body["fallbacks"] as? String, "default")
        XCTAssertEqual((body["output_config"] as? [String: String])?["effort"], "medium")
        XCTAssertEqual((body["messages"] as? [[String: String]])?.first?["content"], "my draft")
        for banned in ["temperature", "top_p", "top_k", "thinking", "stream"] { XCTAssertNil(body[banned], banned) }
    }

    func testARefusalThrowsWithItsCategory() async throws {
        MockURLProtocol.handler = { req in reply(req, 200, #"""
        {"content":[],"stop_reason":"refusal","stop_details":{"type":"refusal","category":"cyber","explanation":null}}
        """#) }
        do {
            _ = try await claude().respond(Prompt(instructions: "", input: "x"))
            XCTFail("answered")
        } catch LanguageModelFailure.refused(let category) {
            XCTAssertEqual(category, "cyber")
        }
    }

    func testNoKeyMeansNoRequest() async throws {
        let m = claude(key: nil)
        let availability = await m.availability()
        XCTAssertEqual(availability, .unavailable("no API key stored for Claude"))
        do {
            _ = try await m.respond(Prompt(instructions: "", input: "x"))
            XCTFail("sent")
        } catch LanguageModelFailure.missingKey {}
        XCTAssertTrue(MockURLProtocol.recorded.isEmpty)
    }

    func testAnErrorCarriesTheAPIsMessageAndOverloadIsRetried() async throws {
        var calls = 0
        MockURLProtocol.handler = { req in
            calls += 1
            if calls == 1 { return reply(req, 529, #"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#, headers: ["retry-after": "0"]) }
            return reply(req, 400, #"{"type":"error","error":{"type":"invalid_request_error","message":"bad field"}}"#)
        }
        do {
            _ = try await claude().respond(Prompt(instructions: "", input: "x"))
            XCTFail("answered")
        } catch LanguageModelFailure.rejected(let status, let message) {
            XCTAssertEqual(status, 400)
            XCTAssertEqual(message, "invalid_request_error: bad field")
        }
        XCTAssertEqual(calls, 2)
    }

    func testTheStreamYieldsOnlyTheAnswersText() async throws {
        MockURLProtocol.handler = { req in reply(req, 200, """
        event: message_start
        data: {"type":"message_start","message":{"id":"msg_1","type":"message"}}

        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"hmm"}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Hello"}}

        event: ping
        data: {"type":"ping"}

        event: content_block_delta
        data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":", world"}}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":12}}

        event: message_stop
        data: {"type":"message_stop"}

        """, headers: ["Content-Type": "text/event-stream"]) }
        var out: [String] = []
        for try await piece in claude().stream(Prompt(instructions: "", input: "x")) { out.append(piece) }
        XCTAssertEqual(out, ["Hello", ", world"])
        let body = json(MockURLProtocol.recorded[0])
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual(body["max_tokens"] as? Int, 64_000)
    }

    func testARefusalMidStreamThrows() async throws {
        MockURLProtocol.handler = { req in reply(req, 200, """
        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Part"}}

        data: {"type":"message_delta","delta":{"stop_reason":"refusal","stop_details":{"category":"bio"}}}

        """) }
        var out: [String] = []
        do {
            for try await piece in claude().stream(Prompt(instructions: "", input: "x")) { out.append(piece) }
            XCTFail("finished")
        } catch LanguageModelFailure.refused(let category) {
            XCTAssertEqual(category, "bio")
        }
        XCTAssertEqual(out, ["Part"])
    }

    func testNoEffortSendsNone() async throws {
        MockURLProtocol.handler = { req in reply(req, 200, #"{"content":[{"type":"text","text":"x"}],"stop_reason":"end_turn"}"#) }
        _ = try await claude(effort: nil).respond(Prompt(instructions: "", input: "x", maxTokens: 50))
        let body = json(MockURLProtocol.recorded[0])
        XCTAssertNil(body["output_config"])
        XCTAssertNil(body["system"])
        XCTAssertEqual(body["max_tokens"] as? Int, 50)
    }

    func testAnthropicLeavesTheDevice() {
        XCTAssertTrue(claude().info.leavesDevice)
    }
}

final class OpenAICompatibleModelTests: XCTestCase {
    override func setUp() { super.setUp(); MockURLProtocol.reset() }
    override func tearDown() { MockURLProtocol.reset(); super.tearDown() }

    func ollama(key: String? = nil) -> OpenAICompatibleModel {
        OpenAICompatibleModel(id: "o", name: "Ollama", model: "llama3.1", base: URL(string: "http://localhost:11434/v1")!,
                              session: MockURLProtocol.makeSession(), key: { key })
    }

    func testChatCompletionsWithSystemAndUser() async throws {
        MockURLProtocol.handler = { req in reply(req, 200, #"{"choices":[{"index":0,"message":{"role":"assistant","content":"Shorter."}}]}"#) }
        let out = try await ollama().respond(Prompt(instructions: "Be concise.", input: "a long draft"))
        XCTAssertEqual(out, "Shorter.")
        let req = MockURLProtocol.recorded[0]
        XCTAssertEqual(req.url?.absoluteString, "http://localhost:11434/v1/chat/completions")
        XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"))
        let body = json(req)
        XCTAssertEqual(body["model"] as? String, "llama3.1")
        XCTAssertEqual(body["messages"] as? [[String: String]],
                       [["role": "system", "content": "Be concise."], ["role": "user", "content": "a long draft"]])
    }

    func testAKeyIsABearerToken() async throws {
        MockURLProtocol.handler = { req in reply(req, 200, #"{"choices":[{"message":{"content":"x"}}]}"#) }
        _ = try await ollama(key: "k-1").respond(Prompt(instructions: "", input: "x"))
        XCTAssertEqual(MockURLProtocol.recorded[0].value(forHTTPHeaderField: "Authorization"), "Bearer k-1")
    }

    func testTheStreamEndsAtDone() async throws {
        MockURLProtocol.handler = { req in reply(req, 200, """
        data: {"choices":[{"delta":{"role":"assistant"}}]}

        data: {"choices":[{"delta":{"content":"Hel"}}]}

        data: {"choices":[{"delta":{"content":"lo"}}]}

        data: [DONE]

        data: {"choices":[{"delta":{"content":"after"}}]}

        """) }
        var out: [String] = []
        for try await p in ollama().stream(Prompt(instructions: "", input: "x")) { out.append(p) }
        XCTAssertEqual(out, ["Hel", "lo"])
    }

    func testAnErrorCarriesItsMessage() async throws {
        MockURLProtocol.handler = { req in reply(req, 404, #"{"error":{"message":"model 'llama9' not found"}}"#) }
        do {
            _ = try await ollama().respond(Prompt(instructions: "", input: "x"))
            XCTFail("answered")
        } catch LanguageModelFailure.rejected(let status, let message) {
            XCTAssertEqual(status, 404)
            XCTAssertEqual(message, "model 'llama9' not found")
        }
    }

    func testOnlyThisMachineKeepsTheDraft() {
        func leaves(_ s: String) -> Bool {
            OpenAICompatibleModel(id: "x", name: "x", model: "m", base: URL(string: s)!).info.leavesDevice
        }
        XCTAssertFalse(leaves("http://localhost:11434/v1"))
        XCTAssertFalse(leaves("http://127.0.0.1:1234/v1"))
        XCTAssertTrue(leaves("http://192.168.0.20:11434/v1"))
        XCTAssertTrue(leaves("https://api.openai.com/v1"))
    }
}

final class ModelRouterTests: XCTestCase {
    var defaults: UserDefaults!
    var suite: String!
    let keys = MemoryKeys()
    let onDevice = StubModel(id: "on-device")

    override func setUp() {
        super.setUp()
        suite = "ModelRouterTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }
    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func router() -> ModelRouter { ModelRouter(defaults: defaults, keys: keys, onDevice: onDevice) }

    func testUnassignedTasksRunOnTheDevice() throws {
        let r = router()
        for task in WritingTask.allCases { XCTAssertEqual(try r.model(for: task).info.id, "on-device") }
        XCTAssertTrue(r.routes().allSatisfy { $0.model?.leavesDevice == false })
    }

    func testAnAssignedTaskRunsOnlyOnItsModel() throws {
        let r = router()
        let claude = ModelConfig.claude()
        try r.save(claude, key: "sk-secret")
        r.assign(.improve, to: claude.id)
        let m = try r.model(for: .improve)
        XCTAssertEqual(m.info.provider, .anthropic)
        XCTAssertTrue(m.info.leavesDevice)
        XCTAssertEqual(try r.model(for: .resultNote).info.id, "on-device")
        // The key is in the key store, not in defaults.
        XCTAssertEqual(keys.keys[claude.id], "sk-secret")
        let stored = defaults.dictionaryRepresentation().values.map { "\($0)" }.joined()
            + String(decoding: defaults.data(forKey: "LanguageModels.configs") ?? Data(), as: UTF8.self)
        XCTAssertFalse(stored.contains("sk-secret"))
    }

    func testRemovingAModelUnassignsItAndDropsItsKey() throws {
        let r = router()
        let local = ModelConfig.ollama(model: "llama3.1")
        try r.save(local, key: "k")
        r.assign(.summarize, to: local.id)
        XCTAssertEqual(try r.model(for: .summarize).info.model, "llama3.1")
        XCTAssertFalse(try r.model(for: .summarize).info.leavesDevice)
        try r.remove(local.id)
        XCTAssertNil(r.assignment(for: .summarize))
        XCTAssertNil(keys.keys[local.id])
        XCTAssertEqual(try r.model(for: .summarize).info.id, "on-device")
    }

    func testAnAssignmentToAMissingModelFallsBackToTheDevice() throws {
        let r = router()
        r.assign(.tags, to: "gone")
        XCTAssertEqual(try r.model(for: .tags).info.id, "on-device")
    }

    func testAnOpenAIServerNeedsAnAddress() throws {
        XCTAssertThrowsError(try router().save(ModelConfig(name: "x", provider: .openAICompatible, model: "m")))
        XCTAssertThrowsError(try router().save(ModelConfig(name: "x", provider: .openAICompatible, model: "m",
                                                           baseURL: "file:///etc")))
    }

    func testWithoutAnOnDeviceModelAnUnassignedTaskSaysSo() {
        let r = ModelRouter(defaults: defaults, keys: keys, onDevice: nil)
        XCTAssertThrowsError(try r.model(for: .improve)) { e in
            guard case LanguageModelFailure.unavailable = e else { return XCTFail("\(e)") }
        }
    }

    func testConfigurationsSurviveANewRouter() throws {
        let claude = ModelConfig.claude(model: "claude-sonnet-5-5")
        try router().save(claude)
        XCTAssertEqual(router().configs, [claude])
    }
}

final class WritingPromptsTests: XCTestCase {
    func testThePromptsAreTheOnesThesisSent() {
        let p = WritingPrompts.improve("abc")
        XCTAssertEqual(p.input, "Improve this text: abc")
        XCTAssertEqual(p.instructions, """
        You are a helpful writing assistant.
        Improve the writing style, grammar, and clarity of the text.
        Maintain the original meaning and tone.
        Keep the length similar to the original.
        Return only the improved text without explanations.
        """)
        XCTAssertEqual(WritingPrompts.tone("t", tone: "formal").instructions.contains("in a formal tone"), true)
    }

    func testTags() {
        XCTAssertEqual(WritingPrompts.parseTags(" whales, song ,, ocean,acoustics,biology,extra", maxTags: 5),
                       ["whales", "song", "ocean", "acoustics", "biology"])
    }

    func testAnOutlineOutOfAFencedAnswer() throws {
        let o = try WritingPrompts.parseOutline("""
        Here it is:
        ```json
        {"title":"Whales","sections":[{"heading":"Song","description":"What they sing"}]}
        ```
        """)
        XCTAssertEqual(o.title, "Whales")
        XCTAssertEqual(o.sections.map(\.heading), ["Song"])
        XCTAssertThrowsError(try WritingPrompts.parseOutline("no json here"))
        XCTAssertThrowsError(try WritingPrompts.parseOutline(#"{"title":"x","sections":[]}"#))
    }
}

final class ModelResultAnnotatorTests: XCTestCase {
    func testOneNotePerResultAndParagraph() async throws {
        let suite = "Annotator-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = StubModel { p in "note for " + (p.input.contains("claim A") ? "A" : "B") }
        let annotator = ModelResultAnnotator(router: ModelRouter(defaults: defaults, keys: MemoryKeys(), onDevice: model))
        func result(_ did: String, _ claim: String) -> IndexResult {
            IndexResult(id: ResultID(did: did, corpus: .arxiv), title: "T", claim: ClaimSpan(text: claim),
                        evaluation: Evaluation(entityOverlap: EntityOverlap(shared: []), rank: 0.9))
        }
        let a = result("did:451:a", "claim A"), b = result("did:451:b", "claim B")
        let n1 = try await annotator.note(for: a, inContextOf: "para 1")
        let n2 = try await annotator.note(for: a, inContextOf: "para 1")
        let n3 = try await annotator.note(for: b, inContextOf: "para 1")
        _ = try await annotator.note(for: a, inContextOf: "para 2")
        XCTAssertEqual([n1, n2, n3], ["note for A", "note for A", "note for B"])
        XCTAssertEqual(model.prompts.count, 3)
        XCTAssertTrue(model.prompts[0].input.contains("para 1"))
        XCTAssertEqual(model.prompts[0].maxTokens, 120)
    }
}

/// Apple's on-device model, for real: `LANGUAGE_MODEL_LIVE_APPLE=1`.
final class AppleFoundationModelLiveTests: XCTestCase {
    func testTheOnDeviceModelAnswersAndStreams() async throws {
        guard ProcessInfo.processInfo.environment["LANGUAGE_MODEL_LIVE_APPLE"] == "1" else {
            throw XCTSkip("LANGUAGE_MODEL_LIVE_APPLE unset")
        }
        guard #available(macOS 26.0, iOS 26.0, *) else { throw XCTSkip("needs macOS 26") }
        let apple = AppleFoundationModel()
        if case .unavailable(let why) = await apple.availability() { throw XCTSkip(why) }
        let tags = WritingPrompts.parseTags(
            try await apple.respond(WritingPrompts.tags("Humpback whales sing complex songs that change each season.", maxTags: 3)),
            maxTags: 3)
        XCTAssertFalse(tags.isEmpty)
        var streamed = ""
        for try await piece in apple.stream(WritingPrompts.concise("This is a sentence that is really quite a lot longer than it actually needs to be.")) {
            streamed += piece
        }
        XCTAssertFalse(streamed.isEmpty)
        print("live apple: tags \(tags); concise: \(streamed)")
    }
}
