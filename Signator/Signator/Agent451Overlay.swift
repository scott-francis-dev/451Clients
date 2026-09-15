//
//  Agent451Overlay.swift
//  Signator
//
//  The "451 agent": a pinpoint of light drills through whatever screen the
//  user is on, then expands into a white translucent chat window. The agent
//  flashes a stylized "451", runs through its situational checks — persona?
//  documents waiting? previous chats? — surfacing a suggestion chip for each
//  finding, and finishes by telling the user where they are and what gesture
//  to use (composed on-device with FoundationModels when available).
//
//  You can also just type. Free text is routed to the same places as the
//  chips ("I want to create a new persona" behaves exactly like tapping
//  Create persona): a keyword pass first, then the on-device model for
//  paraphrases the keywords miss.
//
//  Swipe the window in any direction to fling it away.
//

import SwiftUI
import AuthenticationServices
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Surface finish

/// Liquid Glass where the OS has it, material where it doesn't — the agent's
/// surface finish, so the conversation stops reading as flat gray boxes.
private struct AgentGlass<S: Shape>: ViewModifier {
    let shape: S
    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.ultraThinMaterial, in: shape)
        }
    }
}

extension View {
    func agentGlass(in shape: some Shape) -> some View {
        modifier(AgentGlass(shape: shape))
    }
}

// MARK: - Launch gate

/// The agent introduces itself once per app launch.
enum Agent451Session {
    static var hasGreetedThisLaunch = false
    /// Last known count of documents awaiting signature, so the home surface
    /// can show state instantly on revisits while it refreshes in background.
    static var lastPendingCount = 0
}

// MARK: - Previous chats store

/// Minimal persistence for the agent's chat topics, so "previous chats" has
/// something real to count across launches. Only actual conversations should
/// be recorded — the agent's own appearances don't count as chats.
final class Agent451ChatStore {
    static let shared = Agent451ChatStore()
    private let key = "agent451.chatTopics"

    private init() {
        // Purge auto-logged appearance entries from before chats were gated
        // to real conversations.
        let cleaned = topics.filter { !$0.hasPrefix("Guided ") }
        if cleaned.count != topics.count {
            UserDefaults.standard.set(cleaned, forKey: key)
        }
    }

    var topics: [String] {
        UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    func record(topic: String) {
        var all = topics
        all.append(topic)
        UserDefaults.standard.set(all, forKey: key)
    }
}

// MARK: - Overlay

struct Agent451Overlay: View {
    @ObservedObject var personaManager: PersonaManager
    /// Human description of the screen the agent appeared over ("the actions deck").
    let pageName: String
    /// The one gesture hint for that screen ("Swipe up to see signing actions.").
    let pageInstruction: String
    var onCreatePersona: () -> Void
    var onSignDocuments: () -> Void
    var onDismiss: () -> Void

    private enum Phase { case pinpoint, badge, briefing }
    @State private var phase: Phase = .pinpoint
    /// Lets the little badge morph into the chat window.
    @Namespace private var boxNamespace
    /// Pinpoint glow grows during its brief life, selling the "drilling" feel.
    @State private var drillProgress: CGFloat = 0

    private struct CheckLine: Identifiable {
        let id = UUID()
        var text: String
        var done = false
    }
    @State private var checks: [CheckLine] = []
    @State private var offerCreatePersona = false
    @State private var pendingToSign = 0
    @State private var previousChatCount = 0
    @State private var showTopics = false
    @State private var instruction: String?

    // Typed conversation.
    private struct ChatLine: Identifiable {
        let id = UUID()
        let fromUser: Bool
        let text: String
    }
    @State private var transcript: [ChatLine] = []
    @State private var input = ""
    @State private var isReplying = false
    /// The first typed message names the conversation in Agent451ChatStore.
    @State private var hasRecordedTopic = false
    @FocusState private var inputFocused: Bool

    @State private var dragOffset: CGSize = .zero
    @State private var isDismissing = false

    var body: some View {
        ZStack {
            // Scrim: dims the screen being "drilled through" and blocks it
            // while the agent is up.
            Color.black.opacity(phase == .pinpoint ? 0.5 : 0.3)
                .ignoresSafeArea()

            switch phase {
            case .pinpoint:
                pinpoint
            case .badge:
                Agent451Badge()
                    .matchedGeometryEffect(id: "agent.box", in: boxNamespace)
                    .transition(.scale(scale: 0.05).combined(with: .opacity))
            case .briefing:
                chatWindow
                    .matchedGeometryEffect(id: "agent.box", in: boxNamespace)
            }
        }
        .opacity(isDismissing ? 0 : 1)
        .task { await runSequence() }
    }

    // MARK: Pinpoint of light

    private var pinpoint: some View {
        ZStack {
            // Wide soft halo that blooms as the light "drills in".
            Circle()
                .fill(RadialGradient(colors: [.white.opacity(0.9), .white.opacity(0)],
                                     center: .center, startRadius: 1, endRadius: 60))
                .frame(width: 120, height: 120)
                .scaleEffect(0.4 + drillProgress * 1.4)
                .opacity(0.4 + drillProgress * 0.6)
            // The point itself.
            Circle()
                .fill(.white)
                .frame(width: 7, height: 7)
                .shadow(color: .white, radius: 8)
                .scaleEffect(0.2 + drillProgress * 1.2)
        }
        .transition(.opacity.combined(with: .scale(scale: 3)))
        .onAppear {
            withAnimation(.easeIn(duration: 0.65)) { drillProgress = 1 }
        }
    }

    // MARK: Chat window

    private var chatWindow: some View {
        VStack(spacing: 14) {
            // No logo up here — the intro badge already introduced the agent.
            VStack(alignment: .leading, spacing: 8) {
                ForEach(checks) { line in
                    checkRow(line)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let instruction {
                Text(instruction)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.black.opacity(0.85))
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if !transcript.isEmpty {
                transcriptView
            }

            actionButtons

            if showTopics {
                topicsList
            }

            inputBar

            Label("Swipe to dismiss", systemImage: "hand.draw.fill")
                .font(.caption2)
                .foregroundStyle(.black.opacity(0.4))
                .padding(.top, 2)
        }
        .padding(22)
        .frame(maxWidth: 340)
        .background {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(.white.opacity(0.65))
                .background(.ultraThinMaterial,
                            in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(.white.opacity(0.7), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.35), radius: 30, y: 12)
        .padding(.horizontal, 24)
        .offset(dragOffset)
        // Normal priority: a high-priority drag can swallow the tap that
        // focuses the message field, leaving keystrokes to the system —
        // which reads stray typing as Type to Siri. Swipes that start on
        // non-interactive parts of the window still dismiss it.
        .gesture(dismissDrag)
    }

    private func checkRow(_ line: CheckLine) -> some View {
        HStack(spacing: 8) {
            if line.done {
                Image(systemName: "checkmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(.black.opacity(0.55))
            } else {
                ProgressView()
                    .controlSize(.mini)
                    .tint(.black)
            }
            Text(line.text)
                .font(.footnote)
                .foregroundStyle(.black.opacity(line.done ? 0.65 : 0.85))
        }
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    /// Suggestion chips: compact, tappable versions of what you could also
    /// just type into the field below.
    @ViewBuilder
    private var actionButtons: some View {
        VStack(alignment: .leading, spacing: 6) {
            if offerCreatePersona {
                suggestionChip("Create persona", systemImage: "person.crop.circle.badge.plus") {
                    onCreatePersona()
                }
            }
            if pendingToSign > 0 {
                suggestionChip("Sign \(pendingToSign) document\(pendingToSign == 1 ? "" : "s")",
                               systemImage: "signature") {
                    onSignDocuments()
                }
            }
            if previousChatCount > 0 {
                suggestionChip(previousChatCount >= 10 ? "Previous chats"
                                                       : "\(previousChatCount) previous chat\(previousChatCount == 1 ? "" : "s")",
                               systemImage: "bubble.left.and.bubble.right") {
                    withAnimation(.easeInOut(duration: 0.25)) { showTopics.toggle() }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func suggestionChip(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.black.opacity(0.75))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Capsule().fill(.black.opacity(0.06)))
                .overlay(Capsule().strokeBorder(.black.opacity(0.15), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    // MARK: Typed conversation

    private var transcriptView: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(transcript) { line in
                if line.fromUser {
                    Text(line.text)
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(.black.opacity(0.75)))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                } else {
                    Text(line.text)
                        .font(.subheadline)
                        .foregroundStyle(.black.opacity(0.85))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if isReplying {
                ProgressView()
                    .controlSize(.mini)
                    .tint(.black)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    /// Type to the agent — free text lands in the same places as the chips.
    private var inputBar: some View {
        HStack(spacing: 8) {
            TextField("Agentic 451…", text: $input)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .foregroundStyle(.black)
                .focused($inputFocused)
                .submitLabel(.send)
                .onSubmit(sendInput)
            Button(action: sendInput) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.black.opacity(canSend ? 0.8 : 0.25))
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .accessibilityLabel("Send message")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.white.opacity(0.7)))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(.black.opacity(0.12), lineWidth: 1))
        .contentShape(Rectangle())
        // Tapping anywhere on the bar focuses the field, even when the tap
        // misses the TextField itself.
        .onTapGesture { inputFocused = true }
    }

    private var canSend: Bool {
        !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isReplying
    }

    /// Placeholder history: the recorded topics, newest first. A full chat
    /// transcript UI can replace this later.
    private var topicsList: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(Agent451ChatStore.shared.topics.reversed().prefix(5).enumerated()), id: \.offset) { _, topic in
                HStack(spacing: 6) {
                    Image(systemName: "bubble.left")
                        .font(.caption2)
                    Text(topic)
                        .font(.caption)
                        .lineLimit(1)
                }
                .foregroundStyle(.black.opacity(0.55))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    // MARK: Typed intents

    private enum TypedIntent { case createPersona, signDocuments, previousChats, unknown }

    private func sendInput() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isReplying else { return }
        input = ""
        withAnimation(.easeOut(duration: 0.2)) {
            transcript.append(ChatLine(fromUser: true, text: text))
        }
        // A typed message makes this a real conversation — the first one
        // names it in the store (appearances alone are never recorded).
        if !hasRecordedTopic {
            hasRecordedTopic = true
            Agent451ChatStore.shared.record(topic: String(text.prefix(60)))
        }
        Task { await respond(to: text) }
    }

    private func respond(to text: String) async {
        isReplying = true
        defer { isReplying = false }

        switch await classify(text) {
        case .createPersona:
            await reply("Let's set up your persona — opening it now.")
            try? await Task.sleep(nanoseconds: 700_000_000)
            onCreatePersona()
        case .signDocuments:
            if pendingToSign > 0 {
                await reply("Taking you to the \(pendingToSign) document\(pendingToSign == 1 ? "" : "s") waiting for you.")
            } else {
                await reply("Nothing is waiting for your signature right now — I'll show you the feed.")
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
            onSignDocuments()
        case .previousChats:
            await reply(Agent451ChatStore.shared.topics.isEmpty
                        ? "This is our first chat — nothing earlier to show."
                        : "Here's what we've talked about before.")
            withAnimation(.easeInOut(duration: 0.25)) { showTopics = true }
        case .unknown:
            await reply(await composeFallbackReply(to: text))
        }
    }

    @MainActor
    private func reply(_ text: String) async {
        withAnimation(.easeOut(duration: 0.2)) {
            transcript.append(ChatLine(fromUser: false, text: text))
        }
    }

    /// Maps free text onto the agent's abilities: a fast keyword pass first
    /// (handles typos like "anew persona" for free), then the on-device model
    /// for paraphrases the keywords miss.
    private func classify(_ text: String) async -> TypedIntent {
        let lowered = text.lowercased()
        if lowered.contains("persona") || lowered.contains("identity") {
            return .createPersona
        }
        if lowered.contains("sign") || lowered.contains("document") {
            return .signDocuments
        }
        if lowered.contains("chat") || lowered.contains("history")
            || lowered.contains("conversation") || lowered.contains("talked") {
            return .previousChats
        }
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, visionOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability {
                do {
                    let session = LanguageModelSession(instructions: """
                        Classify the user's request as exactly one word from this list: \
                        persona (they want to create or set up an identity or persona), \
                        sign (they want to sign something or see waiting documents), \
                        chats (they want previous chats or history), \
                        other (anything else). Reply with only that one word.
                        """)
                    let word = try await session.respond(to: text).content
                        .lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                    if word.contains("persona") { return .createPersona }
                    if word.contains("sign") { return .signDocuments }
                    if word.contains("chat") { return .previousChats }
                } catch {
                    // Fall through to .unknown; the fallback reply explains abilities.
                }
            }
        }
        #endif
        return .unknown
    }

    /// When the ask doesn't map to an ability: answer warmly and say what the
    /// agent can actually do — model-composed when available, canned when not.
    private func composeFallbackReply(to text: String) async -> String {
        let canned = "I can set up a persona, take you to documents waiting for your signature, or show our previous chats."
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, visionOS 26.0, *) {
            guard case .available = SystemLanguageModel.default.availability else { return canned }
            do {
                let session = LanguageModelSession(instructions: """
                    You are 451, the in-app guide for Signator, an app for cryptographically \
                    signing documents. You can do exactly three things: create a persona, open \
                    documents waiting for signature, and show previous chats. The user asked for \
                    something else. In one short, warm sentence, respond and mention what you \
                    can do. No emoji, no quotation marks, no preamble.
                    """)
                let composed = try await session.respond(to: text).content
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !composed.isEmpty { return composed }
            } catch {
                // Cosmetic — the canned line covers it.
            }
        }
        #endif
        return canned
    }

    // MARK: Swipe away

    private var dismissDrag: some Gesture {
        DragGesture()
            .onChanged { value in
                dragOffset = value.translation
            }
            .onEnded { value in
                let fling = value.predictedEndTranslation
                if hypot(fling.width, fling.height) > 160 {
                    dismiss(toward: fling)
                } else {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
                        dragOffset = .zero
                    }
                }
            }
    }

    private func dismiss(toward direction: CGSize) {
        let magnitude = max(hypot(direction.width, direction.height), 1)
        let farAway = CGSize(width: direction.width / magnitude * 900,
                             height: direction.height / magnitude * 900)
        withAnimation(.easeIn(duration: 0.25)) {
            dragOffset = farAway
            isDismissing = true
        }
        Task {
            try? await Task.sleep(nanoseconds: 260_000_000)
            onDismiss()
        }
    }

    // MARK: The agent's think-through

    private func runSequence() async {
        // Pinpoint drills for a beat, then bursts into the window.
        try? await Task.sleep(nanoseconds: 700_000_000)
        withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) { phase = .badge }

        // The little Agent 451 badge holds for a second.
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { phase = .briefing }

        // 1 — Persona.
        await think("Checking your persona…")
        try? await Task.sleep(nanoseconds: 500_000_000)
        let persona = personaManager.activePersona()
        if let persona {
            await resolve("Signing as \(persona.name)")
        } else {
            await resolve("No persona yet")
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { offerCreatePersona = true }
        }

        // 2 — Documents to sign (the thesis feed check is the same check).
        await think("Checking for signed documents; retrieving feed…")
        let pending = await pendingDocumentCount()
        if pending > 0 {
            await resolve("\(pending) document\(pending == 1 ? "" : "s") waiting for you")
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { pendingToSign = pending }
        } else {
            await resolve("Nothing waiting for your signature")
        }

        // 3 — Previous chats.
        await think("Checking previous chats…")
        try? await Task.sleep(nanoseconds: 400_000_000)
        let topics = Agent451ChatStore.shared.topics
        await resolve(topics.isEmpty ? "No previous chats"
                                     : "Found \(topics.count) previous chat\(topics.count == 1 ? "" : "s")")
        if !topics.isEmpty {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { previousChatCount = topics.count }
        }

        // Finally: where you are and what to do — on-device model when it's
        // available, canned copy when it isn't.
        let line = await composeInstruction(hasPersona: persona != nil, pending: pending)
        withAnimation(.easeOut(duration: 0.35)) { instruction = line }

        // Put the caret in the message field the moment the briefing is done,
        // so the first keystroke — on-screen or hardware — lands with the
        // agent rather than with the system.

        // Appearances are NOT recorded as chats; only real conversations
        // (once the transcript UI exists) call Agent451ChatStore.record.
    }

    @MainActor
    private func think(_ text: String) async {
        withAnimation(.easeOut(duration: 0.25)) {
            checks.append(CheckLine(text: text))
        }
    }

    @MainActor
    private func resolve(_ text: String) async {
        guard var last = checks.last else { return }
        last.text = text
        last.done = true
        withAnimation(.easeOut(duration: 0.2)) {
            checks[checks.count - 1] = last
        }
    }

    /// Total documents pending signature across all of the user's personas.
    private func pendingDocumentCount() async -> Int {
        let personas = personaManager.personas
        guard !personas.isEmpty else { return 0 }
        var total = 0
        for persona in personas {
            if let docs = try? await DocumentSigningService.fetchPendingDocuments(forSignerDID: persona.id) {
                total += docs.count
            }
        }
        return total
    }

    /// One friendly sentence: what page this is and the gesture to use.
    private func composeInstruction(hasPersona: Bool, pending: Int) async -> String {
        let fallback = "You're on \(pageName). \(pageInstruction)"
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, visionOS 26.0, *) {
            guard case .available = SystemLanguageModel.default.availability else { return fallback }
            do {
                let session = LanguageModelSession(instructions: """
                    You are 451, the in-app guide for Signator, an app for cryptographically \
                    signing documents. Reply with exactly one short, warm sentence that tells \
                    the user what screen they are on and the gesture to use there. No emoji, \
                    no quotation marks, no preamble.
                    """)
                let prompt = """
                    Screen: \(pageName). Gesture hint: \(pageInstruction) \
                    The user \(hasPersona ? "has a persona" : "has not created a persona yet") \
                    and has \(pending) document(s) waiting for signature.
                    """
                let text = try await session.respond(to: prompt).content
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
            } catch {
                // Model hiccups are cosmetic here — the canned line covers it.
            }
        }
        #endif
        return fallback
    }
}

// MARK: - Agent badge

/// The agent's mark: a very small circle holding just "451" — San Francisco
/// (the system face), upright and unbolded. Shown for a second during the
/// intro before morphing into the chat window, and reused as the floating
/// recall button.
struct Agent451Badge: View {
    var body: some View {
        Text("451")
            .font(.system(size: 13, weight: .regular))
            .foregroundStyle(.black.opacity(0.85))
            .frame(width: 40, height: 40)
            .background {
                Circle()
                    .fill(.white.opacity(0.65))
                    .background(.ultraThinMaterial, in: Circle())
            }
            .overlay {
                Circle().strokeBorder(.white.opacity(0.7), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
    }
}

// MARK: - Recall button

/// The badge lingers after the agent is swiped away, so the user can bring
/// the agent back whenever they want.
struct Agent451RecallButton: View {
    var onSummon: () -> Void

    var body: some View {
        Button(action: onSummon) {
            Agent451Badge()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open 451 agent")
    }
}

// MARK: - Shared surface chrome

/// The one backdrop every surface stands on: grouped background with the
/// soft indigo glow the glass refracts.
struct AgentSurfaceBackdrop: View {
    var body: some View {
        ZStack {
            Color.platformGroupedBackground
            LinearGradient(colors: [Color.indigo.opacity(0.20), Color.blue.opacity(0.06), .clear],
                           startPoint: .top, endPoint: .center)
        }
        .ignoresSafeArea()
    }
}

/// The shared top treatment: the 451 badge on the left (the agent's mark —
/// not a button), a title pair, and the menu bar trailing — one look on
/// every surface that used to be a tab.
struct Agent451SurfaceHeader<Trailing: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            Agent451Badge()
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 16) { trailing }
        }
    }
}

/// The three surfaces the menu bar navigates between.
enum AgentSurface { case actions, forYou, people }

/// THE menu bar: same three icons, same order, same size, upper right of
/// every surface. The current surface is lit; badges (count, dot) ride the
/// icons that own that state. This is the app's navigation.
struct AgentMenuBar: View {
    let current: AgentSurface
    var pendingToSign = 0
    var needsPersona = false
    var onNavigate: (AgentSurface) -> Void

    var body: some View {
        HStack(spacing: 16) {
            icon("square.grid.2x2", surface: .actions, label: "Actions")
            icon("tray.and.arrow.down", surface: .forYou, label: "To Sign")
                .overlay(alignment: .topTrailing) {
                    if pendingToSign > 0 {
                        Text("\(pendingToSign)")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(.red))
                            .offset(x: 10, y: -8)
                    }
                }
            icon("person.2", surface: .people, label: "People")
                .overlay(alignment: .topTrailing) {
                    if needsPersona {
                        Circle()
                            .fill(.red)
                            .frame(width: 9, height: 9)
                            .offset(x: 5, y: -4)
                    }
                }
        }
    }

    private func icon(_ name: String, surface: AgentSurface, label: String) -> some View {
        Button {
            if surface != current { onNavigate(surface) }
        } label: {
            Image(systemName: name)
                .font(.title3)
                .foregroundStyle(surface == current ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: - Agent home (Stage 1: the agent IS the launch tab)

/// The 451 agent as the app's home surface, not a visitor: a status briefing
/// (persona? documents waiting? previous chats?), a message field, suggestion
/// chips, and the action deck embedded as a swipeable band. Screens are
/// results the agent takes you to — the same router serves typed text, chips,
/// and the Siri intents.
struct Agent451HomeView: View {
    @ObservedObject var personaManager: PersonaManager
    /// With the tab bar faded away, these are the only doors to the other
    /// surfaces — reachable also by chips, typed intents, and Siri.
    var onOpenSignFeed: () -> Void
    var onOpenPeople: () -> Void = {}

    /// What a briefing row lets you do about itself, right there in the row.
    private enum RowAction { case createPersona, openFeed, showChats }

    /// Which finding a row represents — flights and removals match on this,
    /// not on position, since filed rows leave the list.
    private enum CheckKind { case persona, documents, actions, chats }

    private struct CheckLine: Identifiable {
        let id = UUID()
        let kind: CheckKind
        var text: String
        var done = false
        var action: RowAction? = nil
    }
    private struct ChatLine: Identifiable {
        let id = UUID()
        let fromUser: Bool
        let text: String
    }

    @State private var checks: [CheckLine] = []
    @State private var offerCreatePersona = false
    @State private var pendingToSign = 0
    @State private var previousChatCount = 0
    @State private var showTopics = false

    @State private var transcript: [ChatLine] = []
    @State private var input = ""
    @State private var isReplying = false
    @State private var hasRecordedTopic = false
    @FocusState private var inputFocused: Bool
    /// The typewriter hint shown in the empty message field.
    @State private var ghostText = ""

    // Deck routing — same point-of-need gate as the standalone deck.
    @State private var chosen: SignatorAction?
    @State private var pendingAction: SignatorAction?
    @State private var wantsPersona = false

    // Persona creation runs IN PLACE: the chat card stays, the deck band
    // morphs into the intake's options, questions flow through the same
    // transcript and input. No sheet.
    @StateObject private var intake = PersonaIntakeEngine()
    @State private var inPersonaIntake = false
    /// An access code the user typed or scanned — routes to consent signing.
    @State private var consentCode: String?

    // Briefing findings fly up to the header icon they belong to: the row
    // condenses into a pill, lifts off, and leaves the to-do list — the icon
    // carries the state from then on.
    private enum FlightTarget { case people, tray, actions }
    private enum FlightSpot { case row, header }
    @State private var personaFlight: FlightSpot?
    @State private var feedFlight: FlightSpot?
    @State private var actionsFlight: FlightSpot?
    @State private var personaFlightLabel = ""
    @State private var feedFlightLabel = ""
    @State private var actionsFlightLabel = ""
    @State private var peoplePulse = false
    @State private var trayPulse = false
    @State private var actionsPulse = false

    // Launch choreography: the 451 dot burns through mid-screen, condenses
    // into the badge, flies to the header, and only then does the briefing run.
    private enum HomePhase { case pinpoint, rising, settled }
    @State private var phase: HomePhase = Agent451Session.hasGreetedThisLaunch ? .settled : .pinpoint
    @State private var drillProgress: CGFloat = 0
    @Namespace private var badgeNS

    var body: some View {
        NavigationStack {
            ZStack {
                AgentSurfaceBackdrop()

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        header
                        conversationCard
                        if inPersonaIntake {
                            personaPanel
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        } else {
                            deckBand
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 8)
                }
                .scrollDismissesKeyboard(.immediately)
                .opacity(phase == .settled ? 1 : 0)

                // Scrim the pinpoint burns through; gone once the agent settles.
                Color.black.opacity(phase == .pinpoint ? 0.45 : 0)
                    .ignoresSafeArea()
                    .allowsHitTesting(phase != .settled)

                if phase == .pinpoint {
                    pinpointView
                }
                if phase == .rising {
                    Agent451Badge()
                        .matchedGeometryEffect(id: "agent.badge", in: badgeNS)
                        .transition(.scale(scale: 0.05).combined(with: .opacity))
                }
            }
            .platformNavigationBarVisibility(.hidden)
            .task { await runBriefing() }
            .task { await ghostLoop() }
            .navigationDestination(item: $chosen) { action in
                SignatorActionDestination(action: action, personaManager: personaManager)
            }
            .requiresPersona(
                personaManager,
                isActive: $wantsPersona,
                onSatisfied: {
                    chosen = pendingAction
                    pendingAction = nil
                },
                createPersona: {
                    // Point-of-need gate (deck card tapped without a persona):
                    // the conversation IS the sheet.
                    NavigationStack {
                        Agent451PersonaIntakeView(personaManager: personaManager, action: pendingAction)
                    }
                }
            )
            // In-place creation: the form is a push, not a sheet.
            .navigationDestination(isPresented: $intake.showCreation) {
                PersonaIntakeCreationDestination(engine: intake, personaManager: personaManager)
            }
            .navigationDestination(isPresented: $intake.showProposalEntry) {
                ProposedPersonaEntryView()
                    .environmentObject(personaManager)
            }
            // Creation finished (the form signals through the manager): fold
            // the intake away and refresh the briefing to its new truth.
            .onChange(of: personaManager.dismissCreationFlow) { _, done in
                guard done, inPersonaIntake else { return }
                personaManager.dismissCreationFlow = false
                intake.showCreation = false
                withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { inPersonaIntake = false }
                refreshInstantly()
            }
            // Focus must never straddle a push or sheet transition: an orphaned
            // first responder re-summons the keyboard and desyncs presentation.
            .onChange(of: intake.showCreation) { _, _ in inputFocused = false }
            .onChange(of: wantsPersona) { _, _ in inputFocused = false }
            // System intents land here, in place: Siri persona creation, and
            // consent codes arriving by QR deep link.
            .onReceive(Agent451IntentRouter.shared.$pending) { directive in
                guard let directive else { return }
                Agent451IntentRouter.shared.pending = nil
                switch directive {
                case .createPersona:
                    if !inPersonaIntake { enterPersonaIntake() }
                case .signConsent(let code):
                    consentCode = code
                }
            }
            .navigationDestination(isPresented: Binding(
                get: { consentCode != nil },
                set: { if !$0 { consentCode = nil } }
            )) {
                if let consentCode {
                    ConsentSignFlowView(code: consentCode, personaManager: personaManager)
                }
            }
        }
    }

    // MARK: Pieces

    private var pinpointView: some View {
        ZStack {
            // Wide soft halo that blooms as the light "burns in".
            Circle()
                .fill(RadialGradient(colors: [.white.opacity(0.9), .white.opacity(0)],
                                     center: .center, startRadius: 1, endRadius: 60))
                .frame(width: 120, height: 120)
                .scaleEffect(0.4 + drillProgress * 1.4)
                .opacity(0.4 + drillProgress * 0.6)
            // The point itself.
            Circle()
                .fill(.white)
                .frame(width: 7, height: 7)
                .shadow(color: .white, radius: 8)
                .scaleEffect(0.2 + drillProgress * 1.2)
        }
        .transition(.opacity.combined(with: .scale(scale: 3)))
        .onAppear {
            withAnimation(.easeIn(duration: 0.8)) { drillProgress = 1 }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            if phase == .settled {
                Agent451Badge()
                    .matchedGeometryEffect(id: "agent.badge", in: badgeNS)
            } else {
                // Hold the seat while the badge is in flight.
                Color.clear.frame(width: 40, height: 40)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("451")
                    .font(.headline)
                Text(offerCreatePersona ? "Let's get you set up." : "Here's where things stand.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            // The menu bar — identical to every other surface's, with this
            // surface (Actions) lit. Briefing findings fly into these icons
            // and live on as their badges.
            HStack(spacing: 16) {
                Image(systemName: "square.grid.2x2")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                    .scaleEffect(actionsPulse ? 1.5 : 1)
                    .animation(.spring(response: 0.3, dampingFraction: 0.5), value: actionsPulse)
                    .overlay {
                        if actionsFlight == .header {
                            flightPill(actionsFlightLabel, systemImage: "square.grid.2x2", id: "fly.actions")
                                .scaleEffect(0.25)
                                .opacity(0.2)
                        }
                    }
                    .accessibilityLabel("Actions")
                Button(action: onOpenSignFeed) {
                    Image(systemName: "tray.and.arrow.down")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .scaleEffect(trayPulse ? 1.5 : 1)
                        .animation(.spring(response: 0.3, dampingFraction: 0.5), value: trayPulse)
                        .overlay {
                            if feedFlight == .header {
                                flightPill(feedFlightLabel, systemImage: "tray.and.arrow.down", id: "fly.tray")
                                    .scaleEffect(0.25)
                                    .opacity(0.2)
                            }
                        }
                        .overlay(alignment: .topTrailing) {
                            if pendingToSign > 0 {
                                Text("\(pendingToSign)")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(.red))
                                    .offset(x: 10, y: -8)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("To Sign")
                Button(action: onOpenPeople) {
                    Image(systemName: "person.2")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .scaleEffect(peoplePulse ? 1.5 : 1)
                        .animation(.spring(response: 0.3, dampingFraction: 0.5), value: peoplePulse)
                        .overlay {
                            if personaFlight == .header {
                                flightPill(personaFlightLabel, systemImage: "person.2", id: "fly.people")
                                    .scaleEffect(0.25)
                                    .opacity(0.2)
                            }
                        }
                        // The filed finding lives here now: no persona yet.
                        .overlay(alignment: .topTrailing) {
                            if offerCreatePersona {
                                Circle()
                                    .fill(.red)
                                    .frame(width: 9, height: 9)
                                    .offset(x: 5, y: -4)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("People")
            }
        }
    }

    /// One surface: the agent's status lines, the conversation, and the field
    /// you type into — together, so the agent's work and your reply share a
    /// single pane of glass.
    private var conversationCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(checks) { line in
                // A row about to fly is shown AS the traveling pill — the
                // finding itself condenses and departs, unmistakably.
                if line.kind == .persona, personaFlight == .row {
                    flightPill(personaFlightLabel, systemImage: "person.2", id: "fly.people")
                } else if line.kind == .documents, feedFlight == .row {
                    flightPill(feedFlightLabel, systemImage: "tray.and.arrow.down", id: "fly.tray")
                } else if line.kind == .actions, actionsFlight == .row {
                    flightPill(actionsFlightLabel, systemImage: "square.grid.2x2", id: "fly.actions")
                } else {
                    HStack(spacing: 8) {
                        if line.done {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            ProgressView().controlSize(.mini)
                        }
                        Text(line.text)
                            .font(.footnote)
                            .foregroundStyle(line.done ? .secondary : .primary)
                        Spacer(minLength: 8)
                        // The action lives in the row it's about — no chip section below.
                        if line.done, let action = line.action {
                            rowButton(for: action)
                        }
                    }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }

            if !transcript.isEmpty { transcriptView }

            // The persona conversation flows through the same card.
            if inPersonaIntake {
                ForEach(intake.lines) { line in
                    PersonaIntakeLineView(line: line)
                }
            }

            if showTopics { topicsList }

            Divider()
                .opacity(0.3)
                .padding(.top, 2)

            inputRow
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .agentGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    /// The traveling form of a finding: a bold accent pill that flies from
    /// the row to the header icon and shrinks into it.
    private func flightPill(_ text: String, systemImage: String, id: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color.accentColor))
            .matchedGeometryEffect(id: id, in: badgeNS)
    }

    /// Replaces the deck while the persona conversation runs: the current
    /// question's options, plus the way out.
    private var personaPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Persona setup")
                .font(.headline)
            PersonaIntakeChips(engine: intake)
            Button {
                withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { inPersonaIntake = false }
            } label: {
                Label("Never mind", systemImage: "xmark")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
        }
    }

    private func enterPersonaIntake() {
        withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { inPersonaIntake = true }
        intake.start(action: nil)
    }

    @ViewBuilder
    private func rowButton(for action: RowAction) -> some View {
        switch action {
        case .createPersona:
            rowActionButton("Create") { enterPersonaIntake() }
        case .openFeed:
            rowActionButton("Open") { onOpenSignFeed() }
        case .showChats:
            rowActionButton(showTopics ? "Hide" : "Show") {
                withAnimation(.easeInOut(duration: 0.25)) { showTopics.toggle() }
            }
        }
    }

    private func rowActionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.accentColor))
        }
        .buttonStyle(.plain)
    }

    private var transcriptView: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(transcript) { line in
                if line.fromUser {
                    Text(line.text)
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.accentColor))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                } else {
                    Text(line.text)
                        .font(.subheadline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if isReplying {
                ProgressView().controlSize(.mini)
            }
        }
    }

    private var topicsList: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(Agent451ChatStore.shared.topics.reversed().prefix(5).enumerated()), id: \.offset) { _, topic in
                HStack(spacing: 6) {
                    Image(systemName: "bubble.left").font(.caption2)
                    Text(topic).font(.caption).lineLimit(1)
                }
                .foregroundStyle(.secondary)
            }
        }
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    private var deckBand: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Actions")
                .font(.headline)
            Text("Swipe through what I can do — tap one to start.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            ActionCardDeck(cards: SignatorActions.all.map(\.card)) { card in
                guard let action = SignatorActions.action(id: card.id) else { return }
                if action.needsPersona {
                    pendingAction = action
                    wantsPersona = true
                } else {
                    chosen = action
                }
            }
            // Fill the viewport: the deck runs to near the bottom of the
            // screen instead of leaving a band of dead space.
            .containerRelativeFrame(.vertical) { length, _ in max(420, length * 0.66) }
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
    }

    /// Lives inside the conversation card — no separate floating bar. When
    /// empty, the field types out example asks, typewriter-style: the agent
    /// demonstrating what you could say.
    private var inputRow: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .leading) {
                if input.isEmpty {
                    Text(inPersonaIntake ? intake.placeholder
                                         : (ghostText.isEmpty ? "Agentic 451…" : ghostText))
                        .font(.subheadline)
                        .foregroundStyle(.secondary.opacity(0.75))
                        .lineLimit(1)
                        .allowsHitTesting(false)
                }
                TextField("", text: $input)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .focused($inputFocused)
                    .submitLabel(.send)
                    .onSubmit(sendInput)
            }
            Button(action: sendInput) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title3)
                    .foregroundStyle(canSend ? Color.accentColor : Color.secondary.opacity(0.4))
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .accessibilityLabel("Send message")
        }
        .contentShape(Rectangle())
        .onTapGesture { inputFocused = true }
    }

    private var canSend: Bool {
        !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isReplying
    }

    // MARK: Ghost prompts

    /// Example asks, tuned to the current state — what the typewriter types.
    private var ghostPrompts: [String] {
        var prompts: [String] = []
        if offerCreatePersona {
            prompts.append("Create a new persona for me")
        }
        if pendingToSign > 0 {
            prompts.append("Open the documents waiting for me")
        } else {
            prompts.append("Is anything waiting for my signature?")
        }
        prompts.append("Type a code someone gave you, like 451-7892")
        prompts.append("Show my previous chats")
        prompts.append("What can you do?")
        return prompts
    }

    /// Types each prompt in, holds, backspaces it out, moves to the next.
    /// Pauses whenever the user has typed anything; resumes when cleared.
    private func ghostLoop() async {
        var index = 0
        while !Task.isCancelled {
            guard phase == .settled, input.isEmpty, !inPersonaIntake else {
                if !ghostText.isEmpty { ghostText = "" }
                try? await Task.sleep(nanoseconds: 500_000_000)
                continue
            }
            let prompt = ghostPrompts[index % ghostPrompts.count]
            for character in prompt {
                guard input.isEmpty, !Task.isCancelled else { break }
                ghostText.append(character)
                try? await Task.sleep(nanoseconds: 45_000_000)
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            while !ghostText.isEmpty, !Task.isCancelled {
                ghostText.removeLast()
                try? await Task.sleep(nanoseconds: 14_000_000)
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
            index += 1
        }
    }

    // MARK: Briefing

    private func runBriefing() async {
        // Revisits show current state instantly — the theater runs once per launch.
        if Agent451Session.hasGreetedThisLaunch {
            phase = .settled
            refreshInstantly()
            return
        }
        Agent451Session.hasGreetedThisLaunch = true

        // The dot burns through mid-screen…
        try? await Task.sleep(nanoseconds: 1_100_000_000)
        // …condenses into the badge…
        withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) { phase = .rising }
        try? await Task.sleep(nanoseconds: 750_000_000)
        // …and takes its seat at the top as the surface fades in around it.
        withAnimation(.spring(response: 0.6, dampingFraction: 0.85)) { phase = .settled }
        try? await Task.sleep(nanoseconds: 500_000_000)

        // The briefing runs deliberately — the pauses ARE the point: this is
        // the agent visibly doing the looking so the user doesn't have to.
        // Actionable findings get FILED: they fly to their header icon and
        // leave the list; only calm status lines stay behind.
        await think("Checking your persona…", kind: .persona)
        try? await Task.sleep(nanoseconds: 900_000_000)
        let persona = personaManager.activePersona()
        if let persona {
            await resolve("Signing as \(persona.name)")
        } else {
            await resolve("No persona yet", action: .createPersona)
            offerCreatePersona = true
            await fly(.people, label: "No persona yet")
        }
        try? await Task.sleep(nanoseconds: 350_000_000)

        await think("Checking for documents waiting on you…", kind: .documents)
        // Fetch in parallel, but hold a visible beat even when it's instant.
        async let pendingFetch = pendingDocumentCount()
        try? await Task.sleep(nanoseconds: 900_000_000)
        let pending = await pendingFetch
        Agent451Session.lastPendingCount = pending
        if pending > 0 {
            await resolve("\(pending) document\(pending == 1 ? "" : "s") waiting for you", action: .openFeed)
            pendingToSign = pending
            await fly(.tray, label: "\(pending) to sign")
        } else {
            await resolve("Nothing waiting for your signature")
        }
        try? await Task.sleep(nanoseconds: 350_000_000)

        await think("Counting what I can do for you…", kind: .actions)
        try? await Task.sleep(nanoseconds: 800_000_000)
        let actionCount = SignatorActions.all.count
        await resolve("\(actionCount) actions available")
        await fly(.actions, label: "\(actionCount) actions available")
        try? await Task.sleep(nanoseconds: 350_000_000)

        await think("Checking previous chats…", kind: .chats)
        try? await Task.sleep(nanoseconds: 800_000_000)
        let topics = Agent451ChatStore.shared.topics
        if topics.isEmpty {
            await resolve("No previous chats")
        } else {
            await resolve("Found \(topics.count) previous chat\(topics.count == 1 ? "" : "s")", action: .showChats)
            previousChatCount = topics.count
        }
    }

    /// A finding is FILED: its row condenses into a bold pill, holds a beat so
    /// the eye catches it, then flies to the header icon that owns it and
    /// shrinks in — and the row leaves the to-do list for good. The icon's
    /// badge (tray count, People dot) carries the state from then on.
    @MainActor
    private func fly(_ target: FlightTarget, label: String) async {
        // 1 — the row becomes the pill (pronounced: bold, accent, unmissable).
        withAnimation(.easeOut(duration: 0.3)) {
            switch target {
            case .people:
                personaFlightLabel = label
                personaFlight = .row
            case .tray:
                feedFlightLabel = label
                feedFlight = .row
            case .actions:
                actionsFlightLabel = label
                actionsFlight = .row
            }
        }
        try? await Task.sleep(nanoseconds: 750_000_000)

        // 2 — liftoff: the pill flies to its icon while the list closes the gap.
        withAnimation(.spring(response: 0.7, dampingFraction: 0.82)) {
            switch target {
            case .people:
                personaFlight = .header
                checks.removeAll { $0.kind == .persona }
            case .tray:
                feedFlight = .header
                checks.removeAll { $0.kind == .documents }
            case .actions:
                actionsFlight = .header
                checks.removeAll { $0.kind == .actions }
            }
        }
        try? await Task.sleep(nanoseconds: 750_000_000)

        // 3 — landing: the icon swells to receive it.
        switch target {
        case .people:
            personaFlight = nil
            peoplePulse = true
        case .tray:
            feedFlight = nil
            trayPulse = true
        case .actions:
            actionsFlight = nil
            actionsPulse = true
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        peoplePulse = false
        trayPulse = false
        actionsPulse = false
    }

    /// Current state, no animation — then refresh the pending count quietly.
    /// Filed findings (no persona, documents waiting) never reappear as rows:
    /// their state lives on the header icons.
    private func refreshInstantly() {
        let persona = personaManager.activePersona()
        offerCreatePersona = (persona == nil)
        pendingToSign = Agent451Session.lastPendingCount
        previousChatCount = Agent451ChatStore.shared.topics.count
        checks = Self.instantChecks(persona: persona,
                                    pending: pendingToSign,
                                    chats: previousChatCount)
        Task {
            let pending = await pendingDocumentCount()
            await MainActor.run {
                Agent451Session.lastPendingCount = pending
                pendingToSign = pending
                checks = Self.instantChecks(persona: personaManager.activePersona(),
                                            pending: pending,
                                            chats: previousChatCount)
            }
        }
    }

    private static func instantChecks(persona: Persona?, pending: Int, chats: Int) -> [CheckLine] {
        var rows: [CheckLine] = []
        if let persona {
            rows.append(CheckLine(kind: .persona, text: "Signing as \(persona.name)", done: true))
        }
        // No-persona is filed on the People icon (red dot), not listed here.
        if pending == 0 {
            rows.append(CheckLine(kind: .documents, text: "Nothing waiting for your signature", done: true))
        }
        // Documents-waiting is filed on the tray icon (count badge).
        rows.append(CheckLine(kind: .chats,
                              text: chats > 0 ? "\(chats) previous chat\(chats == 1 ? "" : "s")"
                                              : "No previous chats",
                              done: true,
                              action: chats > 0 ? .showChats : nil))
        return rows
    }

    @MainActor
    private func think(_ text: String, kind: CheckKind) async {
        withAnimation(.easeOut(duration: 0.25)) { checks.append(CheckLine(kind: kind, text: text)) }
    }

    @MainActor
    private func resolve(_ text: String, action: RowAction? = nil) async {
        guard var last = checks.last else { return }
        last.text = text
        last.done = true
        last.action = action
        withAnimation(.easeOut(duration: 0.2)) { checks[checks.count - 1] = last }
    }

    private func pendingDocumentCount() async -> Int {
        let personas = personaManager.personas
        guard !personas.isEmpty else { return 0 }
        var total = 0
        for persona in personas {
            if let docs = try? await DocumentSigningService.fetchPendingDocuments(forSignerDID: persona.id) {
                total += docs.count
            }
        }
        return total
    }

    // MARK: Typed intents

    private enum TypedIntent { case createPersona, signDocuments, previousChats, unknown }

    private func sendInput() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isReplying else { return }
        input = ""
        // In persona mode the same field feeds the intake conversation.
        if inPersonaIntake {
            intake.submit(text)
            return
        }
        withAnimation(.easeOut(duration: 0.2)) {
            transcript.append(ChatLine(fromUser: true, text: text))
        }
        if !hasRecordedTopic {
            hasRecordedTopic = true
            Agent451ChatStore.shared.record(topic: String(text.prefix(60)))
        }
        Task { await respond(to: text) }
    }

    private func respond(to text: String) async {
        isReplying = true
        defer { isReplying = false }

        // A bare access code ("451-7892") opens the document it names — the
        // coach-said-enter-this-code path, no navigation knowledge required.
        let candidate = text.uppercased().replacingOccurrences(of: " ", with: "")
        if candidate.range(of: "^[A-Z0-9]{3}-[A-Z0-9]{4}$", options: .regularExpression) != nil
            || candidate.range(of: "^[A-Z0-9]{7}$", options: .regularExpression) != nil {
            let code = candidate.contains("-")
                ? candidate
                : "\(candidate.prefix(3))-\(candidate.suffix(4))"
            await reply("That looks like a signing code — opening it.")
            try? await Task.sleep(nanoseconds: 400_000_000)
            await MainActor.run { consentCode = code }
            return
        }

        switch await classify(text) {
        case .createPersona:
            await MainActor.run { enterPersonaIntake() }
        case .signDocuments:
            await reply(pendingToSign > 0
                        ? "Taking you to the \(pendingToSign) document\(pendingToSign == 1 ? "" : "s") waiting for you."
                        : "Nothing is waiting right now — I'll show you the feed.")
            try? await Task.sleep(nanoseconds: 600_000_000)
            await MainActor.run { onOpenSignFeed() }
        case .previousChats:
            await reply(Agent451ChatStore.shared.topics.isEmpty
                        ? "This is our first chat — nothing earlier to show."
                        : "Here's what we've talked about before.")
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.25)) { showTopics = true }
            }
        case .unknown:
            await reply(await composeFallbackReply(to: text))
        }
    }

    @MainActor
    private func reply(_ text: String) async {
        withAnimation(.easeOut(duration: 0.2)) {
            transcript.append(ChatLine(fromUser: false, text: text))
        }
    }

    private func classify(_ text: String) async -> TypedIntent {
        let lowered = text.lowercased()
        if lowered.contains("persona") || lowered.contains("identity") { return .createPersona }
        if lowered.contains("sign") || lowered.contains("document") { return .signDocuments }
        if lowered.contains("chat") || lowered.contains("history")
            || lowered.contains("conversation") || lowered.contains("talked") { return .previousChats }
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, visionOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability {
                do {
                    let session = LanguageModelSession(instructions: """
                        Classify the user's request as exactly one word from this list: \
                        persona (they want to create or set up an identity or persona), \
                        sign (they want to sign something or see waiting documents), \
                        chats (they want previous chats or history), \
                        other (anything else). Reply with only that one word.
                        """)
                    let word = try await session.respond(to: text).content
                        .lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                    if word.contains("persona") { return .createPersona }
                    if word.contains("sign") { return .signDocuments }
                    if word.contains("chat") { return .previousChats }
                } catch { }
            }
        }
        #endif
        return .unknown
    }

    private func composeFallbackReply(to text: String) async -> String {
        let canned = "I can set up a persona, take you to documents waiting for your signature, show our previous chats — or swipe the actions below."
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, visionOS 26.0, *) {
            guard case .available = SystemLanguageModel.default.availability else { return canned }
            do {
                let session = LanguageModelSession(instructions: """
                    You are 451, the in-app guide for Signator, an app for cryptographically \
                    signing documents. You can do exactly three things: create a persona, open \
                    documents waiting for signature, and show previous chats; a deck of other \
                    actions sits below your reply. The user asked for something else. In one \
                    short, warm sentence, respond and mention what you can do. No emoji, no \
                    quotation marks, no preamble.
                    """)
                let composed = try await session.respond(to: text).content
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !composed.isEmpty { return composed }
            } catch { }
        }
        #endif
        return canned
    }
}

#Preview("Agent home") {
    Agent451HomeView(personaManager: PersonaManager(), onOpenSignFeed: {})
}

// MARK: - Feed agent (conversation over the To Sign list)

/// The conversational layer on the For You surface. Its knowledge is the
/// concrete list below it: it explains what signing does, answers questions
/// about specific items ("what is number two?"), and OPENS a document when
/// asked to sign one — the first genuinely agentic verb. Same look and
/// manners as the home conversation.
struct SignFeedAgentView: View {
    /// Titles of the pending documents, in list order.
    let items: [String]
    /// Open the sign sheet for the item at this index.
    var onOpenItem: (Int) -> Void

    private struct ChatLine: Identifiable {
        let id = UUID()
        let fromUser: Bool
        let text: String
    }
    @State private var transcript: [ChatLine] = []
    @State private var input = ""
    @State private var isReplying = false
    @State private var ghostText = ""
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(transcript) { line in
                if line.fromUser {
                    Text(line.text)
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.accentColor))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                } else {
                    Text(line.text)
                        .font(.subheadline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if isReplying { ProgressView().controlSize(.mini) }

            if !transcript.isEmpty {
                Divider().opacity(0.3)
            }

            HStack(spacing: 8) {
                ZStack(alignment: .leading) {
                    if input.isEmpty {
                        Text(ghostText.isEmpty ? "Ask about signing…" : ghostText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary.opacity(0.75))
                            .lineLimit(1)
                            .allowsHitTesting(false)
                    }
                    TextField("", text: $input)
                        .textFieldStyle(.plain)
                        .font(.subheadline)
                        .focused($inputFocused)
                        .submitLabel(.send)
                        .onSubmit(send)
                }
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title3)
                        .foregroundStyle(input.trimmingCharacters(in: .whitespaces).isEmpty
                                         ? Color.secondary.opacity(0.4) : Color.accentColor)
                }
                .buttonStyle(.plain)
                .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty || isReplying)
                .accessibilityLabel("Send message")
            }
            .contentShape(Rectangle())
            .onTapGesture { inputFocused = true }
        }
        .padding(14)
        .agentGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .task { await ghostLoop() }
    }

    // MARK: Ghost prompts

    private var ghostPrompts: [String] {
        var prompts = ["What happens when I sign a document?",
                       "Where is this information recorded?"]
        if !items.isEmpty {
            prompts.insert("What is number one on this list?", at: 1)
            prompts.append("Sign the first one")
        }
        return prompts
    }

    private func ghostLoop() async {
        var index = 0
        while !Task.isCancelled {
            guard input.isEmpty else {
                if !ghostText.isEmpty { ghostText = "" }
                try? await Task.sleep(nanoseconds: 500_000_000)
                continue
            }
            let prompt = ghostPrompts[index % ghostPrompts.count]
            for character in prompt {
                guard input.isEmpty, !Task.isCancelled else { break }
                ghostText.append(character)
                try? await Task.sleep(nanoseconds: 45_000_000)
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            while !ghostText.isEmpty, !Task.isCancelled {
                ghostText.removeLast()
                try? await Task.sleep(nanoseconds: 14_000_000)
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
            index += 1
        }
    }

    // MARK: Conversation

    private func send() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isReplying else { return }
        input = ""
        withAnimation(.easeOut(duration: 0.2)) {
            transcript.append(ChatLine(fromUser: true, text: text))
        }
        Task { await respond(to: text) }
    }

    @MainActor
    private func reply(_ text: String) {
        withAnimation(.easeOut(duration: 0.2)) {
            transcript.append(ChatLine(fromUser: false, text: text))
        }
    }

    private func respond(to text: String) async {
        isReplying = true
        defer { isReplying = false }
        let lowered = text.lowercased()

        // What signing means — the education question, answered precisely.
        if lowered.contains("what happens") || (lowered.contains("happens") && lowered.contains("sign")) {
            await reply("Signing computes a fingerprint (hash) of the exact document, and your persona's private key — which never leaves this device — signs that fingerprint. Anyone can then verify that your persona signed that exact document and that it hasn't changed since. It doesn't send the document anywhere; it attaches your verifiable signature to it.")
            return
        }
        if lowered.contains("recorded") || lowered.contains("stored")
            || (lowered.contains("where") && (lowered.contains("information") || lowered.contains("signature"))) {
            await reply("The signature is recorded with the document on the 451 server and its ledger, and a record stays on this device. The document itself never changes — signatures attach alongside it, each one verifiable against the signer's public key.")
            return
        }

        // Questions about, or commands over, the concrete list below.
        if let index = referencedIndex(in: lowered) {
            let title = items[index]
            let wantsSign = lowered.contains("sign") || lowered.contains("open")
            if lowered.contains("send") && (lowered.contains("copy") || lowered.contains(" to ")) {
                await reply("I can open \"\(title)\" for you to sign right now. Sending a copy onward afterwards isn't something I can do yet — that's coming.")
                if wantsSign {
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    await MainActor.run { onOpenItem(index) }
                }
                return
            }
            if wantsSign {
                await reply("Opening \"\(title)\" — review it and sign as your persona.")
                try? await Task.sleep(nanoseconds: 700_000_000)
                await MainActor.run { onOpenItem(index) }
            } else {
                await reply("Number \(index + 1) on the list is \"\(title)\". Say \"sign it\" and I'll open it.")
            }
            return
        }

        await reply(await composeFallback(to: text))
    }

    /// Which list item the user means: ordinals, "number two", #2, a title
    /// fragment, or "it/this" when there's only one.
    private func referencedIndex(in lowered: String) -> Int? {
        guard !items.isEmpty else { return nil }
        let ordinals: [(String, Int)] = [
            ("first", 0), ("second", 1), ("third", 2), ("fourth", 3), ("fifth", 4),
            ("number one", 0), ("number two", 1), ("number three", 2),
            ("number four", 3), ("number five", 4),
            ("number 1", 0), ("number 2", 1), ("number 3", 2), ("number 4", 3), ("number 5", 4),
            ("#1", 0), ("#2", 1), ("#3", 2), ("#4", 3), ("#5", 4),
        ]
        for (phrase, index) in ordinals where lowered.contains(phrase) {
            return index < items.count ? index : nil
        }
        for (index, title) in items.enumerated()
        where title.count >= 4 && lowered.contains(title.lowercased()) {
            return index
        }
        if items.count == 1,
           lowered.contains("sign it") || lowered.contains("this document") || lowered == "sign" {
            return 0
        }
        return nil
    }

    private func composeFallback(to text: String) async -> String {
        let canned = "Ask me what signing does, where signatures are recorded, or about anything on the list — or say \"sign the first one.\""
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, visionOS 26.0, *) {
            guard case .available = SystemLanguageModel.default.availability else { return canned }
            let listContext = items.isEmpty
                ? "The signing list is currently empty."
                : "The user's pending documents, in order:\n"
                    + items.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
            do {
                let session = LanguageModelSession(instructions: """
                    You are 451, the in-app guide on the signing feed of Signator, an app for \
                    cryptographically signing documents. \(listContext) \
                    Signing hashes the exact document and the user's on-device persona key signs \
                    the hash; signatures are recorded with the document on the server and ledger. \
                    Answer in one or two short, warm sentences. No emoji, no quotation marks.
                    """)
                let composed = try await session.respond(to: text).content
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !composed.isEmpty { return composed }
            } catch { }
        }
        #endif
        return canned
    }
}

// MARK: - Persona intake engine

/// The persona-intake conversation as pure state: the script, the collected
/// answers, and the chips as data. Rendered by the standalone sheet view AND
/// embedded live in the agent home — one machine, two surfaces.
@MainActor
final class PersonaIntakeEngine: ObservableObject {
    /// The action that triggered creation; shapes the purpose prefill.
    private(set) var action: SignatorAction?

    enum Step {
        case method         // Sign in with Apple to prefill, or manual — first exchange
        case name           // real name or a variation
        case houseChoice    // business name / employer / own house
        case houseBusiness  // typing the business name
        case houseEmployer  // typing the work email
        case employerPath   // access-proof vs ratification: choose how to proceed
        case houseOwn       // naming their own house
        case orgDomain      // organizational persona: which domain
        case orgName        // organizational persona: display name
        case confirm        // ratify and continue to the form
    }

    struct Line: Identifiable {
        let id = UUID()
        let fromUser: Bool
        let text: String
    }

    /// A tappable option, as data — each surface renders it its own way.
    struct Chip: Identifiable {
        let id = UUID()
        let title: String
        let systemImage: String
        let action: () -> Void
    }

    @Published var step: Step = .name
    @Published var lines: [Line] = []
    @Published var showCreation = false
    @Published var showProposalEntry = false

    // Collected answers (read by the creation-form destination).
    private(set) var chosenName = ""
    private(set) var chosenHouse = ""
    private(set) var employerEmail: String?
    /// Set when this is an organizational persona (Lori claiming woford.edu);
    /// rides into creation as a verification request, never into the handle.
    private(set) var orgDomain: String?

    /// Sign in with Apple is offered as the conversation's first exchange.
    var offersAppleSignIn: Bool { step == .method }

    /// The current question's options, as data.
    var chips: [Chip] {
        switch step {
        case .method:
            return [Chip(title: "Set up manually", systemImage: "keyboard") { self.askName() }]
        case .name:
            guard let real = AppleIDPrefill.craftedName else { return [] }
            return [Chip(title: "Use \(real)", systemImage: "person.crop.circle") { self.acceptName(real) }]
        case .houseChoice:
            return [
                Chip(title: "I have a business name", systemImage: "building.2") { self.askBusiness() },
                Chip(title: "Join my employer by email", systemImage: "envelope") { self.askEmployer() },
                Chip(title: "Create my own publishing house", systemImage: "house") { self.askOwnHouse() },
                Chip(title: "I manage an organization's domain", systemImage: "building.columns") { self.askOrgDomain() },
            ]
        case .employerPath:
            return [
                Chip(title: "Use \(chosenHouse) as my label", systemImage: "tag") { self.confirmIdentity() },
                Chip(title: "My employer sent me a proposal", systemImage: "qrcode") { self.showProposalEntry = true },
                Chip(title: "Create my own house instead", systemImage: "house") { self.askOwnHouse() },
            ]
        case .houseOwn:
            guard let crafted = AppleIDPrefill.craftedPublishingHouse else { return [] }
            let pretty = prettyHouse(crafted)
            return [Chip(title: "Use \(pretty)", systemImage: "house") { self.acceptOwnHouse(pretty) }]
        case .orgName:
            guard let orgDomain else { return [] }
            let suggested = houseName(fromDomain: orgDomain)
            guard !suggested.isEmpty else { return [] }
            return [Chip(title: "Use \(suggested)", systemImage: "building.columns") { self.acceptOrgName(suggested) }]
        case .confirm:
            return [
                Chip(title: "Looks right — continue", systemImage: "checkmark.circle") {
                    Agent451ChatStore.shared.record(topic: "Persona setup")
                    self.showCreation = true
                },
                Chip(title: "Start over", systemImage: "arrow.counterclockwise") { self.restart() },
            ]
        case .houseBusiness, .houseEmployer, .orgDomain:
            return []
        }
    }

    /// Feed a typed message into the conversation.
    func submit(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        user(trimmed)
        handle(trimmed)
    }

    var placeholder: String {
        switch step {
        case .method:        return "Your name…"
        case .name:          return "Your name…"
        case .houseChoice:   return "Type a choice, or a house name…"
        case .houseBusiness: return "Business name…"
        case .houseEmployer: return "name@company.com"
        case .employerPath:  return "Choose an option…"
        case .houseOwn:      return "Your publishing house…"
        case .orgDomain:     return "woford.edu"
        case .orgName:       return "Organization name…"
        case .confirm:       return "Anything to change?"
        }
    }

    // MARK: Script

    private func agent(_ text: String) {
        withAnimation(.easeOut(duration: 0.25)) {
            lines.append(Line(fromUser: false, text: text))
        }
    }

    private func user(_ text: String) {
        withAnimation(.easeOut(duration: 0.25)) {
            lines.append(Line(fromUser: true, text: text))
        }
    }

    func start(action: SignatorAction? = nil) {
        guard lines.isEmpty else { return }
        self.action = action
        if let explanation = action?.personaExplanation {
            agent(explanation)
        }
        agent("Let's set up your persona — two quick questions.")
        if AppleIDPrefill.craftedName != nil {
            // We already know who they are from a previous Apple authorization.
            askName()
        } else {
            // Apple sign-in lives IN the conversation — no intermediate screen.
            step = .method
            agent("You can sign in with Apple to prefill your name and email, or we can do it manually — just type your name if you'd rather.")
        }
    }

    private func askName() {
        step = .name
        if let real = AppleIDPrefill.craftedName {
            agent("Do you want to use your real name — \(real)? Or some variation?")
        } else {
            agent("What name should go on your work? Your real name, or some variation.")
        }
    }

    func handleAppleSignIn(_ result: Result<ASAuthorization, Error>) {
        switch result {
        case .success(let authorization):
            guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential else {
                agent("I couldn't read your Apple ID details — no problem, we'll do it manually.")
                askName()
                return
            }
            AppleIDPrefill.remember(credential)
            if AppleIDPrefill.craftedName != nil {
                askName()
            } else {
                // Apple only shares name/email on the very first authorization.
                agent("Apple only shares your details the first time you ever authorize an app, so just type them.")
                askName()
            }
        case .failure(let error):
            if (error as? ASAuthorizationError)?.code == .canceled { return }
            agent("Sign in with Apple didn't complete — we'll do it manually.")
            askName()
        }
    }

    private func handle(_ text: String) {
        switch step {
        case .method:        acceptName(text)   // typing a name IS choosing manual
        case .name:          acceptName(text)
        case .houseChoice:   interpretHouseChoice(text)
        case .houseBusiness: acceptBusiness(text)
        case .houseEmployer: acceptEmployerEmail(text)
        case .employerPath:  interpretEmployerPath(text)
        case .houseOwn:      acceptOwnHouse(text)
        case .orgDomain:     acceptOrgDomain(text)
        case .orgName:       acceptOrgName(text)
        case .confirm:       interpretConfirm(text)
        }
    }

    private func acceptName(_ name: String) {
        chosenName = name
        step = .houseChoice
        agent("Good — \(name) it is.")
        agent("You'll need a house to publish from. Do you have a business name you want to publish under, an employer to join using your work email, or should we create your own publishing house?")
    }

    private func interpretHouseChoice(_ text: String) {
        let lowered = text.lowercased()
        if text.contains("@") {
            acceptEmployerEmail(text)
        } else if lowered.contains("business") {
            askBusiness()
        } else if lowered.contains("employer") || lowered.contains("email") || lowered.contains("join") {
            askEmployer()
        } else if lowered.contains("organization") || lowered.contains("organisation")
                    || lowered.contains("university") || lowered.contains("i manage")
                    || lowered.contains("our domain") {
            askOrgDomain()
        } else if lowered.contains("own") || lowered.contains("create") || lowered.contains("my house") {
            askOwnHouse()
        } else {
            // Most natural reply is just typing the house name itself.
            acceptBusiness(text)
        }
    }

    private func askOrgDomain() {
        step = .orgDomain
        agent("That makes this an organizational persona — the identity that will prove control of the domain itself, and later delegate subdomains and members. What's the domain?")
    }

    private func acceptOrgDomain(_ text: String) {
        let domain = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard domain.contains("."), !domain.contains("@"), !domain.contains(" ") else {
            agent("That doesn't look like a domain — something like woford.edu.")
            return
        }
        orgDomain = domain
        step = .orgName
        agent("And what's the organization's display name?")
    }

    private func acceptOrgName(_ text: String) {
        chosenName = text
        chosenHouse = text
        confirmIdentity()
    }

    private func askBusiness() {
        step = .houseBusiness
        agent("What's the business name you publish under?")
    }

    private func askEmployer() {
        step = .houseEmployer
        agent("What's your work email? Personal addresses (iCloud, Gmail) won't work here — this needs your employer's own domain.")
    }

    private func askOwnHouse() {
        step = .houseOwn
        if let crafted = AppleIDPrefill.craftedPublishingHouse {
            agent("We can create your own house. How about \(prettyHouse(crafted))? Or type another name.")
        } else {
            agent("What should we call your publishing house?")
        }
    }

    private func acceptBusiness(_ text: String) {
        chosenHouse = text
        confirmIdentity()
    }

    private static let personalDomains: Set<String> = [
        "icloud.com", "me.com", "mac.com", "gmail.com", "googlemail.com",
        "yahoo.com", "outlook.com", "hotmail.com", "live.com", "aol.com", "proton.me", "protonmail.com"
    ]

    private func acceptEmployerEmail(_ text: String) {
        step = .houseEmployer
        guard let at = text.firstIndex(of: "@"), text.distance(from: text.startIndex, to: at) > 0,
              text[text.index(after: at)...].contains(".") else {
            agent("That doesn't look like an email — try name@company.com, or tap one of the other options.")
            step = .houseChoice
            return
        }
        let domain = String(text[text.index(after: at)...]).lowercased()
        if Self.personalDomains.contains(domain) {
            agent("That looks like a personal address. An employer's house comes from their own domain — or we can create your own house instead.")
            step = .houseChoice
            return
        }
        employerEmail = text
        chosenHouse = houseName(fromDomain: domain)
        step = .employerPath
        agent("One distinction worth being precise about. Verifying \(text) proves you can receive mail there — that's a fact about you, and we'll do that verification step.")
        agent("It doesn't mean \(chosenHouse) vouches for you. That only happens when they claim \(domain) or send you a persona proposal. Until then, your handle lives under 451.info with \(chosenHouse) as an unratified label.")
    }

    private func acceptOwnHouse(_ text: String) {
        chosenHouse = text
        confirmIdentity()
    }

    private func interpretEmployerPath(_ text: String) {
        let lowered = text.lowercased()
        if lowered.contains("propos") || lowered.contains("token") || lowered.contains("code") {
            showProposalEntry = true
        } else if lowered.contains("own") || lowered.contains("create") {
            askOwnHouse()
        } else {
            confirmIdentity()
        }
    }

    private func confirmIdentity() {
        step = .confirm
        if let orgDomain {
            agent("Here's the organizational persona: \(chosenName), with the label \(orgDomain) — the bare domain, nothing appended. You'll ratify it on the next screen. Afterwards, prove control by publishing a signed TXT record (Edit Persona → Verify a Domain); then you can delegate subdomains and members from there.")
        } else if let employerEmail {
            agent("Here's your identity: \(chosenName) @ \(chosenHouse), rooted under 451.info, with \(employerEmail) attached for verification. Verified email means you had access to that address — nothing more. The exact handle is ratified on the next screen, since it's permanent.")
        } else {
            agent("Here's your identity: \(chosenName) @ \(chosenHouse). The form is prefilled from this — the exact handle is ratified there, since it's permanent.")
        }
    }

    private func interpretConfirm(_ text: String) {
        let lowered = text.lowercased()
        if lowered.contains("yes") || lowered.contains("right") || lowered.contains("continue")
            || lowered.contains("ok") || lowered.contains("good") {
            Agent451ChatStore.shared.record(topic: "Persona setup")
            showCreation = true
        } else {
            restart()
        }
    }

    private func restart() {
        chosenName = ""
        chosenHouse = ""
        employerEmail = nil
        orgDomain = nil
        step = .name
        agent("No problem — from the top. What name should go on your work?")
    }

    /// "silver-books.com" → "Silver Books"; "long.publishing" → "Long".
    private func houseName(fromDomain domain: String) -> String {
        let core = domain.split(separator: ".").dropLast().last.map(String.init) ?? domain
        return core.replacingOccurrences(of: "-", with: " ")
            .split(separator: " ")
            .map { $0.capitalized }
            .joined(separator: " ")
    }

    /// "francis.house" → "Francis House" for display; the creation view
    /// re-normalizes whatever the user ratifies.
    private func prettyHouse(_ raw: String) -> String {
        raw.replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ")
            .map { $0.capitalized }
            .joined(separator: " ")
    }
}

// MARK: - Persona intake renderers

/// One conversation bubble, agent or user — shared by the sheet and the home.
struct PersonaIntakeLineView: View {
    let line: PersonaIntakeEngine.Line

    var body: some View {
        if line.fromUser {
            Text(line.text)
                .font(.subheadline)
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.accentColor))
                .frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            Text(line.text)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .agentGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The engine's options for the current question: the Apple button when the
/// method is being chosen, then the chips.
struct PersonaIntakeChips: View {
    @ObservedObject var engine: PersonaIntakeEngine

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if engine.offersAppleSignIn {
                SignInWithAppleButton(.continue) { request in
                    request.requestedScopes = [.fullName, .email]
                } onCompletion: { result in
                    engine.handleAppleSignIn(result)
                }
                .frame(height: 44)
                .clipShape(Capsule())
            }
            ForEach(engine.chips) { chip in
                Button(action: chip.action) {
                    Label(chip.title, systemImage: chip.systemImage)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .agentGlass(in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The prefilled ratification form, built from what the conversation collected.
struct PersonaIntakeCreationDestination: View {
    @ObservedObject var engine: PersonaIntakeEngine
    @ObservedObject var personaManager: PersonaManager

    var body: some View {
        if let orgDomain = engine.orgDomain {
            // Organizational persona: the label IS the bare domain — own
            // domains never root under 451.info. Display name stays the
            // org's name; ownership is proved afterwards in DomainClaimView.
            PersonaCreationView(personaManager: personaManager,
                                initialIsPublicPersona: true,
                                initialUseCustomDomain: true,
                                initialName: engine.chosenName,
                                initialRequestedDomain: orgDomain,
                                initialCustomDomain: orgDomain,
                                initialHandle: orgDomain,
                                initialPurpose: .publishing)
        } else {
            PersonaCreationView(personaManager: personaManager,
                                initialIsPublicPersona: true,
                                initialName: engine.chosenName.isEmpty ? AppleIDPrefill.craftedName : engine.chosenName,
                                initialEmail: engine.employerEmail ?? AppleIDPrefill.email,
                                initialPublishingHouse: engine.chosenHouse.isEmpty ? AppleIDPrefill.craftedPublishingHouse : engine.chosenHouse,
                                initialPurpose: engine.action?.personaPurpose ?? .publishing)
        }
    }
}

// MARK: - Persona intake sheet

/// The standalone rendering of the intake conversation, used where creation
/// is entered from outside the agent home (welcome sheet, personas list,
/// point-of-need gates). On the home itself, the same engine runs embedded.
struct Agent451PersonaIntakeView: View {
    @ObservedObject var personaManager: PersonaManager
    /// The action that triggered creation; shapes the purpose prefill.
    let action: SignatorAction?

    @StateObject private var engine = PersonaIntakeEngine()
    @State private var input = ""
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(spacing: 12) {
            Agent451Badge()
                .padding(.top, 8)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(engine.lines) { line in
                            PersonaIntakeLineView(line: line).id(line.id)
                        }
                    }
                    .padding(.horizontal, 4)
                }
                .scrollDismissesKeyboard(.immediately)
                .onChange(of: engine.lines.count) { _, _ in
                    if let last = engine.lines.last {
                        withAnimation(.easeOut(duration: 0.25)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }

            PersonaIntakeChips(engine: engine)

            inputBar
        }
        .padding(20)
        .background {
            // A soft glow instead of flat gray — the glass has something to refract.
            ZStack {
                Color.platformBackground
                LinearGradient(colors: [Color.indigo.opacity(0.22), Color.blue.opacity(0.08), .clear],
                               startPoint: .top, endPoint: .center)
            }
            .ignoresSafeArea()
        }
        .navigationTitle("Your Persona")
        .inlineNavigationTitle()
        // Drop focus before any push or dismissal — an orphaned first
        // responder re-summons the keyboard on whatever screen is behind.
        .onChange(of: engine.showCreation) { _, _ in inputFocused = false }
        .onChange(of: engine.showProposalEntry) { _, _ in inputFocused = false }
        .onDisappear { inputFocused = false }
        .onAppear { engine.start(action: action) }
        .navigationDestination(isPresented: $engine.showCreation) {
            PersonaIntakeCreationDestination(engine: engine, personaManager: personaManager)
        }
        // Ratification proper: the employer proposed the persona; entirely
        // different trust shape from verifying email access.
        .navigationDestination(isPresented: $engine.showProposalEntry) {
            ProposedPersonaEntryView()
                .environmentObject(personaManager)
        }
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            TextField(engine.placeholder, text: $input)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .focused($inputFocused)
                .submitLabel(.send)
                .autocorrectionDisabled(engine.step == .houseEmployer)
                .onSubmit(send)
            Button(action: send) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title3)
                    .foregroundStyle(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                     ? Color.secondary.opacity(0.4) : Color.accentColor)
            }
            .buttonStyle(.plain)
            .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityLabel("Send message")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .agentGlass(in: Capsule())
        .contentShape(Rectangle())
        .onTapGesture { inputFocused = true }
    }

    private func send() {
        engine.submit(input)
        input = ""
    }
}

#Preview("Persona intake") {
    NavigationStack {
        Agent451PersonaIntakeView(personaManager: PersonaManager(),
                                  action: SignatorActions.action(id: "signdoc"))
    }
}

#Preview("451 agent") {
    ZStack {
        LinearGradient(colors: [.indigo, .black], startPoint: .top, endPoint: .bottom)
            .ignoresSafeArea()
        Agent451Overlay(
            personaManager: PersonaManager(),
            pageName: "the actions deck",
            pageInstruction: "Swipe up to see signing actions.",
            onCreatePersona: {},
            onSignDocuments: {},
            onDismiss: {}
        )
    }
}
