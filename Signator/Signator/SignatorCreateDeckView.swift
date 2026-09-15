//
//  SignatorCreateDeckView.swift
//  Signator
//
//  The "Create" surface: Signator's create actions presented as a swipeable,
//  full-screen card deck (shared `ActionCardDeck` from Common).
//
//  `SignatorActions.all` is the SINGLE SOURCE OF TRUTH for the create actions —
//  their copy, background images, destination route, and whether they require a
//  persona. Tapping a card pushes its real flow; actions that need a persona
//  prompt creation at the point of need (Common's `.requiresPersona`).
//

import SwiftUI
import AuthenticationServices
import CoreImage.CIFilterBuiltins
import CryptoKit
import PhotosUI

// MARK: - Action catalog (single source of truth)

/// Where a create-action goes when chosen.
enum SignatorActionRoute: Hashable {
    case signDocument
    case signIn
    case requestInstitution
    case capture                // camera evidence capture (witness, machinery, presence)
    case attest                 // review-and-sign: the tap IS the whole interaction
    case notarize
    case template
    case consent                // open-signing consent form, distributed by access code
    case sealCredentials        // self-attested credential package: private content, public seal
    case milestoneContract      // two parties + a mutually appointed verifier
    case milestoneVerdicts      // the appointed verifier's verdict flow
    case verifyCredentials      // check a sealed package against its seal
    case validateSignatures     // verify a document's signatures cryptographically
    case placeholder            // flow not built yet
}

/// One create-action. The one canonical description used by the Create deck
/// (and any future action surface). Produces an `ActionDeckCard` for the deck.
struct SignatorAction: Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let systemImage: String
    let imageName: String?
    let tint: Color
    let actionLabel: String
    let route: SignatorActionRoute
    /// Whether starting this action requires an active persona (prompted at point of need).
    let needsPersona: Bool
    /// The persona purpose to preselect when this action prompts creation.
    var personaPurpose: PersonaPurpose = .publishing
    /// Action-specific copy shown on the persona gate explaining why a persona is needed.
    var personaExplanation: String = "You need a persona — your verifiable signing identity — to continue."
    /// For `.attest` routes: the exact statement the persona signs.
    var attestationStatement: String? = nil

    var card: ActionDeckCard {
        ActionDeckCard(id: id, title: title, subtitle: subtitle,
                       imageName: imageName, systemImage: systemImage,
                       tint: tint, actionLabel: actionLabel)
    }
}

enum SignatorActions {
    /// The canonical list of create actions (formerly duplicated in
    /// SignRequestsView.quickActions).
    static let all: [SignatorAction] = [
        SignatorAction(id: "signdoc", title: "Sign a Document",
                       subtitle: "Send a document for signatures.",
                       systemImage: "doc.text", imageName: "SignDocument", tint: .indigo,
                       actionLabel: "Start signing", route: .signDocument, needsPersona: true,
                       personaPurpose: .publishing,
                       personaExplanation: "Signing a document attaches your verifiable identity to it. Before you pick a document, you'll create a persona — the identity you'll sign as."),
        SignatorAction(id: "signin", title: "Sign in with Signator",
                       subtitle: "Authenticate to any Signator-enabled service.",
                       systemImage: "person.badge.shield.checkmark.fill", imageName: "DigitalLock", tint: .blue,
                       actionLabel: "Sign in", route: .signIn, needsPersona: true,
                       personaPurpose: .publishing,
                       personaExplanation: "Signing in with Signator proves who you are to a service. Your persona is the identity you'll present when you sign in."),
        SignatorAction(id: "institution", title: "Request Institution Access",
                       subtitle: "Apply for a role credential at a healthcare institution.",
                       systemImage: "building.2.crop.circle.fill", imageName: nil, tint: .pink,
                       actionLabel: "Request access", route: .requestInstitution, needsPersona: true,
                       personaPurpose: .legal,
                       personaExplanation: "Institution access is granted to a professional identity. Your persona will hold the role credential you're requesting."),
        SignatorAction(id: "witness", title: "Capture Witness Video",
                       subtitle: "Record a witness statement for the record.",
                       systemImage: "video.fill", imageName: "Protest2", tint: .purple,
                       actionLabel: "Capture", route: .capture, needsPersona: true,
                       personaPurpose: .proof,
                       personaExplanation: "A witness recording is only as strong as the identity behind it. Your persona certifies who captured the statement."),
        SignatorAction(id: "machinery", title: "Document Presence of Machinery or Real Property",
                       subtitle: "Capture evidence of on-site assets.",
                       systemImage: "building.2", imageName: "machine", tint: .brown,
                       actionLabel: "Document", route: .capture, needsPersona: true,
                       personaPurpose: .proof,
                       personaExplanation: "Evidence of on-site assets is certified by whoever captures it. Your persona is the identity behind the record."),
        SignatorAction(id: "valuable", title: "Acknowledge Receipt of Valuable",
                       subtitle: "Confirm receipt of high-value items.",
                       systemImage: "shippingbox.fill", imageName: "Diamonds", tint: .teal,
                       actionLabel: "Acknowledge", route: .attest, needsPersona: true,
                       personaPurpose: .proof,
                       personaExplanation: "An acknowledgment of receipt is a signed statement. Your persona is the identity that signs it.",
                       attestationStatement: "I acknowledge receipt of the valuable item(s) presented to me, in the condition presented, at the date and time of this signature."),
        SignatorAction(id: "credentials", title: "Sign and Submit Credentials",
                       subtitle: "Seal your credentials: private content, public timestamp.",
                       systemImage: "doc.badge.gearshape", imageName: "Diploma", tint: .orange,
                       actionLabel: "Seal credentials", route: .sealCredentials, needsPersona: true,
                       personaPurpose: .publishing,
                       personaExplanation: "A credential package is attested and sealed in your name, permanently. Your persona is the identity the attestation binds to."),
        SignatorAction(id: "consent", title: "Sign Consent / Assent Form",
                       subtitle: "Collect consent and assent signatures.",
                       systemImage: "checklist", imageName: "Consent", tint: .green,
                       actionLabel: "Collect signatures", route: .consent, needsPersona: true,
                       personaPurpose: .legal,
                       personaExplanation: "The consent form is issued in your name — everyone who signs sees who's asking. Your persona signs as the form's issuer."),
        SignatorAction(id: "medrecords", title: "Acknowledge Receipt of Medical Records",
                       subtitle: "Confirm medical record delivery.",
                       systemImage: "heart.text.square", imageName: "Xray", tint: .cyan,
                       actionLabel: "Acknowledge", route: .attest, needsPersona: true,
                       personaPurpose: .proof,
                       personaExplanation: "Acknowledging delivery of medical records is a signed statement. Your persona is the identity that signs it.",
                       attestationStatement: "I acknowledge receipt of the medical records delivered to me as of the date and time of this signature."),
        SignatorAction(id: "notarize", title: "Notarize a Document",
                       subtitle: "Witness a signing in person; issue a notarial certificate.",
                       systemImage: "checkmark.seal", imageName: "Notary", tint: .mint,
                       actionLabel: "Notarize", route: .notarize, needsPersona: true,
                       personaPurpose: .legal,
                       personaExplanation: "The notarial certificate is issued and signed in your name — your persona is the notary of record."),
        SignatorAction(id: "event", title: "Acknowledge that an Event Occurred",
                       subtitle: "Create a verified event record.",
                       systemImage: "calendar.badge.checkmark", imageName: "Acknowledge", tint: .blue,
                       actionLabel: "Acknowledge", route: .attest, needsPersona: true,
                       personaPurpose: .proof,
                       personaExplanation: "A verified event record carries the signature of someone who was there. Your persona is that identity.",
                       attestationStatement: "I attest that the event in question occurred, and that I am recording this acknowledgment at the date and time of this signature."),
        SignatorAction(id: "validatesign", title: "Validate a Human Signed a Document",
                       subtitle: "Verify every signature on a document, cryptographically.",
                       systemImage: "person.text.rectangle", imageName: "DocumentSign", tint: .indigo,
                       actionLabel: "Validate", route: .validateSignatures, needsPersona: false),
        SignatorAction(id: "presence", title: "Validate that a Person Appeared at a Time and Location",
                       subtitle: "Capture presence with time and place.",
                       systemImage: "location.fill", imageName: "PeopleTalking", tint: .purple,
                       actionLabel: "Validate", route: .capture, needsPersona: true,
                       personaPurpose: .proof,
                       personaExplanation: "A presence record ties a person to a time and place. Your persona certifies who captured it."),
        SignatorAction(id: "milestone", title: "Sign a Completion of Milestones",
                       subtitle: "A milestone contract with a mutually appointed verifier.",
                       systemImage: "flag.checkered", imageName: "Milestone", tint: .red,
                       actionLabel: "Draft contract", route: .milestoneContract, needsPersona: true,
                       personaPurpose: .proof,
                       personaExplanation: "A milestone contract is executed between personas — yours signs as a contracting party."),
        SignatorAction(id: "thirdparty", title: "Sign a Milestone as an Independent Third Party",
                       subtitle: "Issue signed verdicts under your verifier appointments.",
                       systemImage: "person.2.badge.checkmark", imageName: "ThirdPartyValidation", tint: .orange,
                       actionLabel: "Issue verdicts", route: .milestoneVerdicts, needsPersona: true,
                       personaPurpose: .proof,
                       personaExplanation: "Verdicts are signed by the verifier persona both parties appointed — yours."),
        SignatorAction(id: "validatecreds", title: "Validate Credentials of Professional",
                       subtitle: "Check a sealed credential package against its seal.",
                       systemImage: "person.crop.circle.badge.checkmark", imageName: "ValidateCredentials", tint: .teal,
                       actionLabel: "Verify", route: .verifyCredentials, needsPersona: false),
        SignatorAction(id: "template", title: "Start from a Template",
                       subtitle: "Build from a reusable template.",
                       systemImage: "square.grid.2x2", imageName: "Templates", tint: .green,
                       actionLabel: "Choose template", route: .template, needsPersona: true,
                       personaPurpose: .publishing,
                       personaExplanation: "Documents you build from a template are signed and sent as you. Your persona is that signing identity."),
    ]

    static func action(id: String) -> SignatorAction? { all.first { $0.id == id } }
}

// MARK: - Create deck

struct SignatorCreateDeckView: View {
    @ObservedObject var personaManager: PersonaManager
    /// The action currently being navigated to.
    @State private var chosen: SignatorAction?
    /// The action tapped, awaiting a persona (point-of-need gate).
    @State private var pending: SignatorAction?
    @State private var wantsPersona = false

    var body: some View {
        NavigationStack {
            ActionCardDeck(cards: SignatorActions.all.map(\.card)) { card in
                guard let action = SignatorActions.action(id: card.id) else { return }
                if action.needsPersona {
                    // Gate on a persona; requiresPersona either proceeds immediately
                    // (one exists) or prompts creation, then proceeds.
                    pending = action
                    wantsPersona = true
                } else {
                    chosen = action
                }
            }
            // Keep the deck itself full-screen (no bar); pushed flows show their own.
            .platformNavigationBarVisibility(.hidden)
            .navigationDestination(item: $chosen) { action in
                SignatorActionDestination(action: action, personaManager: personaManager)
            }
            .requiresPersona(
                personaManager,
                isActive: $wantsPersona,
                onSatisfied: {
                    chosen = pending
                    pending = nil
                },
                createPersona: {
                    // The agent IS the sheet: the conversation opens directly,
                    // with Sign in with Apple as its first exchange.
                    NavigationStack {
                        Agent451PersonaIntakeView(personaManager: personaManager, action: pending)
                    }
                }
            )
        }
    }

}

/// Routes a create-action to its real, already-built flow. Shared by the
/// Create deck and the 451 agent home. Unbuilt flows show a placeholder.
struct SignatorActionDestination: View {
    let action: SignatorAction
    @ObservedObject var personaManager: PersonaManager

    var body: some View {
        switch action.route {
        case .signDocument:       SendSigningFlowView(personaManager: personaManager)
        case .signIn:             SignatorSignInInitiatorView().environmentObject(personaManager)
        case .requestInstitution: RequestInstitutionAccessView().environmentObject(personaManager)
        case .capture:            QuickActionMediaCaptureView(title: action.title)
        case .attest:             AttestationFlowView(action: action, personaManager: personaManager)
        case .notarize:           NotarizeDocumentFlowView(personaManager: personaManager)
        case .template:           TemplateSelectionFlowView(personaManager: personaManager)
        case .consent:            ConsentFormFlowView(personaManager: personaManager)
        case .sealCredentials:    CredentialSealFlowView(personaManager: personaManager)
        case .milestoneContract:  MilestoneContractComposerView(personaManager: personaManager)
        case .milestoneVerdicts:  MilestoneVerdictsView(personaManager: personaManager)
        case .verifyCredentials:  CredentialVerifyFlowView(personaManager: personaManager)
        case .validateSignatures: SignatureValidateFlowView(personaManager: personaManager)
        case .placeholder:        placeholder
        }
    }

    private var placeholder: some View {
        VStack(spacing: 16) {
            Image(systemName: "sparkles")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("This workflow is being prepared.")
                .font(.headline)
            Text("We'll add the full experience soon.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .padding()
        .navigationTitle("Coming soon")
        .inlineNavigationTitle()
    }
}

// MARK: - Persona gate

/// Apple provides the user's name and email only on the FIRST authorization
/// for this app — later sign-ins return nil — so persist them the moment we
/// get them and prefill persona creation from storage thereafter.
enum AppleIDPrefill {
    private static let nameKey = "appleSignIn.prefillName"
    private static let emailKey = "appleSignIn.prefillEmail"

    static var name: String? {
        get { UserDefaults.standard.string(forKey: nameKey) }
        set { UserDefaults.standard.set(newValue, forKey: nameKey) }
    }

    static var email: String? {
        get { UserDefaults.standard.string(forKey: emailKey) }
        set { UserDefaults.standard.set(newValue, forKey: emailKey) }
    }

    /// Store whatever the credential carries (first authorization only).
    static func remember(_ credential: ASAuthorizationAppleIDCredential) {
        if let components = credential.fullName {
            let formatted = PersonNameComponentsFormatter.localizedString(from: components, style: .default)
            if !formatted.isEmpty { name = formatted }
        }
        if let credentialEmail = credential.email, !credentialEmail.isEmpty {
            email = credentialEmail
        }
    }

    // ── Crafted suggestions (all editable by the user) ─────────────
    //
    // The email's domain (icloud.com, gmail.com, …) is NEVER used in a
    // suggestion — 451 doesn't own those names. Only the local part is
    // mined, and PersonaCreationView roots the composed handle under
    // 451's own default domain.

    private static func tokens(_ s: String?) -> [String] {
        guard let s else { return [] }
        return s.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    /// Dotted, sanitized email local part: "Francis.Home+tag@icloud.com" → "francis.home".
    static var emailLocalPart: String? {
        guard let email, let at = email.firstIndex(of: "@") else { return nil }
        var local = String(email[..<at])
        if let plus = local.firstIndex(of: "+") { local = String(local[..<plus]) }
        let parts = tokens(local)
        return parts.isEmpty ? nil : parts.joined(separator: ".")
    }

    /// Best-effort person name: the Apple account name, else the humanized
    /// email local part ("francis.home" → "Francis Home").
    static var craftedName: String? {
        if let name, !name.isEmpty { return name }
        guard let local = emailLocalPart else { return nil }
        return local.split(separator: ".").map { String($0).capitalized }.joined(separator: " ")
    }

    /// Publishing-house label suggestion:
    /// - the email local part when it isn't just the person's name ("francis.home")
    /// - else family name + ".house" ("francis.house")
    /// - else "publishing.house" when all we had was the email
    static var craftedPublishingHouse: String? {
        let appleName = tokens(name)
        if let local = emailLocalPart, !appleName.isEmpty,
           Set(local.split(separator: ".").map(String.init)) != Set(appleName) {
            return local
        }
        if let family = appleName.last { return family + ".house" }
        return emailLocalPart != nil ? "publishing.house" : nil
    }
}

/// Shown by `requiresPersona` when an action needs a persona and none exists.
/// Explains — in the tapped action's own words — why a persona is required,
/// offers Sign in with Apple to prefill name/email, manual setup, and help.
struct PersonaGateView: View {
    @ObservedObject var personaManager: PersonaManager
    /// The action that triggered the gate; nil falls back to generic copy.
    let action: SignatorAction?

    @State private var showCreation = false
    @State private var showHelp = false
    @State private var appleErrorMessage: String?
    /// Shown when Apple authorizes but withholds name/email (anything after
    /// the first-ever authorization, or while a revocation is still
    /// propagating): let the user type them right here instead.
    @State private var needsManualDetails = false
    @State private var manualName = ""
    @State private var manualEmail = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Spacer()

                Image(systemName: action?.systemImage ?? "person.crop.circle.badge.plus")
                    .font(.system(size: 44))
                    .foregroundStyle(action?.tint ?? .blue)

                Text("First, create your persona")
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)

                Text(action?.personaExplanation ??
                     "You need a persona — your verifiable signing identity — to continue.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                Text("This takes about a minute, and you only do it once.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                if let appleErrorMessage {
                    Text(appleErrorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }

                Spacer()

                if needsManualDetails {
                    VStack(spacing: 12) {
                        Text("You're signed in with Apple, but Apple only shares your name and email the first time you ever authorize an app. Enter them once and we'll remember them.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)

                        TextField("Your name", text: $manualName)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled(true)

                        TextField("Email", text: $manualEmail)
                            .textFieldStyle(.roundedBorder)
                            .platformAutocapitalization(.never)
                            .platformKeyboardType(.emailAddress)
                            .autocorrectionDisabled(true)

                        Button {
                            let name = manualName.trimmingCharacters(in: .whitespacesAndNewlines)
                            let email = manualEmail.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !name.isEmpty { AppleIDPrefill.name = name }
                            if !email.isEmpty { AppleIDPrefill.email = email }
                            showCreation = true
                        } label: {
                            Text("Continue")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(manualName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } else {
                    VStack(spacing: 12) {
                        SignInWithAppleButton(.continue) { request in
                            request.requestedScopes = [.fullName, .email]
                        } onCompletion: { result in
                            handleAppleSignIn(result)
                        }
                        .frame(height: 48)

                        Button {
                            showCreation = true
                        } label: {
                            Text("Set up manually")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)

                        Button("What's a persona?") {
                            showHelp = true
                        }
                        .font(.footnote)
                    }
                }
            }
            .padding(24)
            .navigationDestination(isPresented: $showCreation) {
                // The 451 agent walks name + publishing house conversationally,
                // then opens PersonaCreationView prefilled (Apple ID prefill
                // still seeds its suggestions).
                Agent451PersonaIntakeView(personaManager: personaManager, action: action)
            }
            .sheet(isPresented: $showHelp) {
                NavigationStack {
                    PersonaHelpView()
                }
            }
        }
    }

    private func handleAppleSignIn(_ result: Result<ASAuthorization, Error>) {
        switch result {
        case .success(let authorization):
            guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential else {
                appleErrorMessage = "Could not read your Apple ID details. You can set up manually instead."
                return
            }
            let sharedName = credential.fullName.map {
                PersonNameComponentsFormatter.localizedString(from: $0, style: .default)
            } ?? ""
            print("🍎 Apple credential — name: \(sharedName.isEmpty ? "NOT shared" : sharedName), email: \(credential.email ?? "NOT shared"), user: \(credential.user), realUserStatus: \(credential.realUserStatus.rawValue)")
            AppleIDPrefill.remember(credential)
            print("🍎 Prefill after storing — name: \(AppleIDPrefill.name ?? "nil"), email: \(AppleIDPrefill.email ?? "nil"), craftedName: \(AppleIDPrefill.craftedName ?? "nil"), craftedHouse: \(AppleIDPrefill.craftedPublishingHouse ?? "nil")")

            // Apple only shares name/email on the FIRST authorization. If we
            // got nothing now and have nothing stored, collect them here so
            // the crafting pipeline works regardless of Apple's cache.
            if AppleIDPrefill.craftedName == nil {
                appleErrorMessage = nil
                needsManualDetails = true
                return
            }
            appleErrorMessage = nil
            showCreation = true

        case .failure(let error):
            if (error as? ASAuthorizationError)?.code == .canceled { return }
            appleErrorMessage = "Sign in with Apple didn't complete. You can set up manually instead."
        }
    }
}

// MARK: - Consent form (Coach Johnson's clipboard, retired)

/// Use case: coach Johnson needs every parent to consent to the club rules.
/// He writes (or pastes) the rules, declares what each signer must provide,
/// publishes — and gets back one access code for the whole room. Parents
/// enter the code, fill the declared fields, and sign; no emails collected,
/// no paper. The document is open-signing: signers are unknown and unbounded.
struct ConsentFormFlowView: View {
    @ObservedObject var personaManager: PersonaManager

    @State private var title = ""
    @State private var rules = ""
    @State private var wantsEmail = true
    @State private var wantsPhone = true
    @State private var wantsChildName = false

    /// A custom question the coach adds ("Does your son or daughter have a
    /// ride to practice?" — Yes / Not always). Maps onto VariableManifest.
    private struct ConsentQuestion: Identifiable {
        enum Kind: String, CaseIterable { case yesNo = "Yes / No", choices = "Choices", text = "Text" }
        let id = UUID()
        var prompt: String
        var kind: Kind
        var options: [String]
    }
    @State private var questions: [ConsentQuestion] = []
    @State private var newPrompt = ""
    @State private var newKind: ConsentQuestion.Kind = .yesNo
    @State private var newOptions = ""

    @State private var isPublishing = false
    @State private var errorMessage: String?
    @State private var publishedCode: String?
    @State private var publishedDocumentId: String?

    /// What a parent will actually be ASKED: name and email auto-fill from
    /// their persona, so only persona-less fields and custom questions count.
    private var askedCount: Int {
        (wantsPhone ? 1 : 0) + (wantsChildName ? 1 : 0) + questions.count
    }

    var body: some View {
        Group {
            if let code = publishedCode {
                codeScreen(code)
            } else {
                form
            }
        }
        .navigationTitle("Consent Form")
        .inlineNavigationTitle()
    }

    // MARK: Authoring

    private var form: some View {
        Form {
            Section {
                TextField("e.g. Falcons U8 — Club Rules Consent", text: $title)
            } header: {
                Text("What are they consenting to?")
            }

            Section {
                TextEditor(text: $rules)
                    .frame(minHeight: 160)
                    .font(.subheadline)
            } header: {
                Text("The Rules / Terms")
            } footer: {
                Text("Shown to every signer before they can consent.")
            }

            Section {
                LabeledContent("Full name") { Text("Auto-filled").foregroundColor(.secondary) }
                Toggle("Email address", isOn: $wantsEmail)
                Toggle("Phone number", isOn: $wantsPhone)
                Toggle("Child's name", isOn: $wantsChildName)
            } header: {
                Text("Each Signer Provides")
            } footer: {
                Text("Name and email fill themselves from the signer's persona — they're never asked. Collected answers attach to each signature.")
            }

            Section {
                ForEach(questions) { question in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(question.prompt)
                            .font(.subheadline)
                        Text(question.kind == .choices ? question.options.joined(separator: " · ")
                             : question.kind.rawValue)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .onDelete { questions.remove(atOffsets: $0) }

                VStack(alignment: .leading, spacing: 8) {
                    TextField("e.g. Does your child have a ride to practice?", text: $newPrompt)
                    Picker("Answer type", selection: $newKind) {
                        ForEach(ConsentQuestion.Kind.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    if newKind == .choices {
                        TextField("Options, comma-separated (e.g. Yes, Not always)", text: $newOptions)
                            .font(.footnote)
                    }
                    Button {
                        addQuestion()
                    } label: {
                        Label("Add Question", systemImage: "plus.circle")
                            .font(.subheadline)
                    }
                    .disabled(!canAddQuestion)
                }
            } header: {
                Text("Questions (Optional)")
            } footer: {
                if askedCount > 5 {
                    Text("Parents will answer \(askedCount) questions. Every extra question costs signatures — is each one worth it?")
                        .foregroundColor(.orange)
                } else if askedCount > 0 {
                    Text("Parents will answer \(askedCount) question\(askedCount == 1 ? "" : "s") — everything else fills itself.")
                }
            }

            Section {
                Button {
                    Task { await publish() }
                } label: {
                    HStack {
                        if isPublishing { ProgressView() }
                        Text(isPublishing ? "Publishing…" : "Publish & Get Code")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(!canPublish)
            } footer: {
                Text("You'll get one access code to share with the whole room. Anyone with the code can read, fill in their details, and sign.")
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "xmark.circle.fill")
                        .font(.caption).foregroundColor(.red)
                }
            }
        }
    }

    private var canPublish: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !rules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isPublishing
    }

    private var canAddQuestion: Bool {
        let prompt = newPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return false }
        if newKind == .choices {
            return parsedOptions.count >= 2
        }
        return true
    }

    private var parsedOptions: [String] {
        newOptions.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func addQuestion() {
        questions.append(ConsentQuestion(
            prompt: newPrompt.trimmingCharacters(in: .whitespacesAndNewlines),
            kind: newKind,
            options: newKind == .choices ? parsedOptions : []
        ))
        newPrompt = ""
        newOptions = ""
        newKind = .yesNo
    }

    // MARK: Template assembly

    /// The consent form as a variable-bearing template: the rules, then one
    /// {{slot}} per thing the signer provides. Name/email carry `resolvesFrom`
    /// so they auto-fill from the signer's persona and are never asked. This
    /// is the variable model's first live publish site.
    private func buildTemplate(issuer: Persona) -> VariableTemplate {
        var manifests: [VariableManifest] = []
        var infoLines: [String] = []

        manifests.append(VariableManifest(
            key: "signer_name", label: "Full name", dataType: .person,
            prompt: "Your full name", resolvesFrom: "NAME"))
        infoLines.append("Full name: {{signer_name}}")

        if wantsEmail {
            manifests.append(VariableManifest(
                key: "signer_email", label: "Email", dataType: .text,
                prompt: "Your email address", resolvesFrom: "PRIVATE.EMAIL"))
            infoLines.append("Email: {{signer_email}}")
        }
        if wantsPhone {
            manifests.append(VariableManifest(
                key: "signer_phone", label: "Phone", dataType: .text,
                prompt: "Your phone number"))
            infoLines.append("Phone: {{signer_phone}}")
        }
        if wantsChildName {
            manifests.append(VariableManifest(
                key: "child_name", label: "Child's name", dataType: .person,
                prompt: "Your child's name"))
            infoLines.append("Child's name: {{child_name}}")
        }

        for (index, question) in questions.enumerated() {
            let key = "q\(index + 1)"
            switch question.kind {
            case .yesNo:
                manifests.append(VariableManifest(
                    key: key, label: question.prompt, dataType: .boolean,
                    prompt: question.prompt, options: ["Yes", "No"]))
            case .choices:
                manifests.append(VariableManifest(
                    key: key, label: question.prompt, dataType: .enumValue,
                    prompt: question.prompt, options: question.options))
            case .text:
                manifests.append(VariableManifest(
                    key: key, label: question.prompt, dataType: .text,
                    prompt: question.prompt))
            }
            infoLines.append("\(question.prompt) {{\(key)}}")
        }

        let content = """
        \(title.trimmingCharacters(in: .whitespacesAndNewlines))

        Issued by: \(issuer.name) (\(issuer.handle))

        \(rules.trimmingCharacters(in: .whitespacesAndNewlines))

        CONSENT
        By signing, I confirm that I have read these terms and consent to abide by them,
        and I attest that the information I have provided below is true.

        INFORMATION PROVIDED BY SIGNER
        \(infoLines.joined(separator: "\n"))
        """

        return VariableTemplate(content: content, variables: manifests)
    }

    // MARK: The code screen — hold your phone up to the room

    private func codeScreen(_ code: String) -> some View {
        ScrollView {
            VStack(spacing: 20) {
                Text(title)
                    .font(.headline)
                    .multilineTextAlignment(.center)

                Text(code)
                    .font(.system(size: 44, weight: .bold, design: .monospaced))
                    .kerning(2)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.green.opacity(0.12)))
                    .textSelection(.enabled)

                ConsentQRCodeView(content: "signator://consent?code=\(code)")
                    .frame(width: 200, height: 200)

                Text("Show this to the room. Anyone can enter the code (or scan) in Signator, read the rules, fill in their details, and sign.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                ShareLink(item: "Sign the \"\(title)\" consent form in Signator with code \(code)") {
                    Label("Share Code", systemImage: "square.and.arrow.up")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)

                if let publishedDocumentId {
                    Text("Document \(publishedDocumentId)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 24)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        }
    }

    // MARK: Publish

    private func publish() async {
        guard let issuer = personaManager.activePersona() else {
            errorMessage = "No active persona to issue the form as."
            return
        }
        await MainActor.run { isPublishing = true; errorMessage = nil }
        defer { Task { @MainActor in isPublishing = false } }

        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let template = buildTemplate(issuer: issuer)
        let documentText = template.content
        let clientDocumentId = UUID().uuidString

        var metadata = DocumentMetadata451(
            id: clientDocumentId,
            title: trimmedTitle,
            description: "Consent form — open signing by access code",
            type: "consent-form",
            signers: [.init(did: issuer.id, role: "author", displayName: issuer.name)]
        )
        // The contract the parent-side flow reads: that signing is open to
        // anyone holding the code, and (via `variables`) exactly what to ask.
        // "openSigning" used to live here. The server never read it — it reads
        // `signingPolicy == "open"` — so no access code was ever minted and the flow
        // reported "the server did not mint an access code" every single time. It is
        // now declared through the envelope, in the key the server actually reads.
        metadata.customFields = [
            "requestType": "consent-form",
            "issuerDID": issuer.id,
            "issuerName": issuer.name
        ]
        // The variable model's publish bridge: the walk emits one object per
        // slot (question order preserved) into the metadata, so any client —
        // and the server's index — knows the form without re-parsing the body.
        metadata.attachVariables(template.variableIndexObjects())
        // Also carried flat in customFields, because that's the one channel
        // guaranteed to round-trip through the by-access-code fetch today.
        // The signer's client renders rules + questions from these alone.
        if let variablesData = try? JSONEncoder().encode(template.variableIndexObjects()),
           let variablesJSON = String(data: variablesData, encoding: .utf8) {
            metadata.customFields?["consentVariables"] = variablesJSON
        }
        metadata.customFields?["consentText"] = documentText

        do {
            // Private: a consent form is readable by the parents who sign it, not the world.
            // Open signing is a separate question from access rights, and the server treats
            // them separately — this is what lets a coach publish without a domain.
            let body = try Server451DocumentEnvelope.make(
                content: documentText,
                metadata: metadata,
                author: issuer,
                accessRights: .privateRights,
                signingPolicy: "open"
            )
            let response = try await DocumentSigningService.uploadDocument(
                documentData: body,
                originalFilename: "consent-form.json",
                metadata: nil,
                useEmbeddedMetadata: true
            )

            // Keep the coach's own record (and the code) locally — this is
            // what the roster view will read.
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("consent-\(UUID().uuidString).txt")
            try? documentText.write(to: tmp, atomically: true, encoding: .utf8)
            if let saved = try? InitiatedSigningStore.shared.copyDocumentToStore(
                sourceURL: tmp, documentUUID: response.documentId,
                version: "1", contentType: "text/plain") {
                let record = InitiatedSigningRecord(
                    id: UUID().uuidString,
                    documentUUID: response.documentId,
                    version: "1",
                    title: trimmedTitle,
                    originalFilename: "consent-form.txt",
                    savedFilePath: saved.relativePath,
                    fileSize: Int64(documentText.utf8.count),
                    contentType: "text/plain",
                    createdAt: ISO8601DateFormatter().string(from: Date()),
                    metadata: metadata.customFields ?? [:],
                    contractParties: [],
                    authors: [issuer.name],
                    accessCode: response.accessCode
                )
                InitiatedSigningStore.shared.append(record)
            }

            await MainActor.run {
                publishedDocumentId = response.documentId
                if let code = response.accessCode {
                    publishedCode = code
                } else {
                    errorMessage = "Published, but the server did not mint an access code — signers can't reach it by code yet."
                }
            }
        } catch {
            await MainActor.run {
                errorMessage = "Could not publish the form. \(error.localizedDescription)"
            }
        }
    }
}

/// Minimal QR rendering (CoreImage) — big enough to scan across a gym.
struct ConsentQRCodeView: View {
    let content: String

    var body: some View {
        if let cgImage = Self.qrImage(for: content) {
            #if canImport(UIKit)
            Image(uiImage: UIImage(cgImage: cgImage))
                .interpolation(.none)
                .resizable()
                .scaledToFit()
            #else
            Image(nsImage: NSImage(cgImage: cgImage, size: .zero))
                .interpolation(.none)
                .resizable()
                .scaledToFit()
            #endif
        }
    }

    private static func qrImage(for string: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        return CIContext().createCGImage(scaled, from: scaled.extent)
    }
}

// MARK: - Consent signing (Jenny's side)

/// The signer's half of the consent loop: arrive with a code, read the rules,
/// answer the form's declared questions one at a time, and sign — one
/// signature covering both the terms and the truth of the answers. A signer
/// with no persona is gated at the sign button, where the agent's intake
/// conversation creates one at the point of need.
struct ConsentSignFlowView: View {
    let code: String
    @ObservedObject var personaManager: PersonaManager
    @Environment(\.dismiss) private var dismiss

    @State private var document: DocumentSigningService.PendingDocument?
    @State private var loadError: String?
    @State private var consentText = ""
    /// Questions actually asked (no persona auto-fill available).
    @State private var toAsk: [VariableManifest] = []
    /// Slots that fill themselves from the signer's persona at signing time.
    @State private var autoFilled: [VariableManifest] = []
    @State private var askIndex = 0
    @State private var answers: [String: String] = [:]
    @State private var answerText = ""

    @State private var wantsSign = false
    @State private var isSigning = false
    @State private var signError: String?
    @State private var signed = false

    private var issuerName: String {
        document?.metadata?["issuerName"] ?? "The issuer"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header

                if let loadError {
                    Label(loadError, systemImage: "xmark.circle.fill")
                        .font(.footnote)
                        .foregroundColor(.red)
                } else if document == nil {
                    HStack { Spacer(); ProgressView("Fetching the form…"); Spacer() }
                        .padding(.vertical, 40)
                } else if signed {
                    doneCard
                } else {
                    rulesCard
                    if askIndex < toAsk.count {
                        questionCard
                    } else {
                        reviewCard
                    }
                }
            }
            .padding(16)
        }
        .scrollDismissesKeyboard(.immediately)
        .background {
            ZStack {
                Color.platformBackground
                LinearGradient(colors: [Color.green.opacity(0.14), Color.blue.opacity(0.05), .clear],
                               startPoint: .top, endPoint: .center)
            }
            .ignoresSafeArea()
        }
        .navigationTitle("Consent")
        .inlineNavigationTitle()
        .task { await load() }
        // No persona yet? The sign button gates into the agent's intake
        // conversation, then signing proceeds.
        .requiresPersona(
            personaManager,
            isActive: $wantsSign,
            onSatisfied: { Task { await sign() } },
            createPersona: {
                NavigationStack {
                    Agent451PersonaIntakeView(personaManager: personaManager, action: nil)
                }
            }
        )
    }

    // MARK: Pieces

    private var header: some View {
        HStack(spacing: 12) {
            Agent451Badge()
            VStack(alignment: .leading, spacing: 2) {
                Text(document?.displayTitle ?? "Code \(code)")
                    .font(.headline)
                    .lineLimit(2)
                if document != nil {
                    Text("\(issuerName) asks for your consent.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
        }
    }

    private var rulesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("What you're consenting to", systemImage: "text.quote")
                .font(.subheadline.weight(.semibold))
            Text(consentText)
                .font(.footnote)
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .agentGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var questionCard: some View {
        let question = toAsk[askIndex]
        return VStack(alignment: .leading, spacing: 10) {
            Text("Question \(askIndex + 1) of \(toAsk.count)")
                .font(.caption)
                .foregroundColor(.secondary)
            Text(question.prompt)
                .font(.subheadline.weight(.medium))

            let options = question.options ?? (question.dataType == .boolean ? ["Yes", "No"] : nil)
            if let options {
                ForEach(options, id: \.self) { option in
                    Button {
                        answerCurrent(option)
                    } label: {
                        Text(option)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .agentGlass(in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else {
                HStack(spacing: 8) {
                    TextField("Your answer…", text: $answerText)
                        .textFieldStyle(.plain)
                        .font(.subheadline)
                        .onSubmit { submitTypedAnswer() }
                    Button {
                        submitTypedAnswer()
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.title3)
                            .foregroundStyle(answerText.trimmingCharacters(in: .whitespaces).isEmpty
                                             ? Color.secondary.opacity(0.4) : Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .disabled(answerText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .agentGlass(in: Capsule())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .agentGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var reviewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Your answers", systemImage: "checkmark.circle")
                .font(.subheadline.weight(.semibold))

            ForEach(toAsk) { question in
                HStack(alignment: .top) {
                    Text(question.label)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(answers[question.key] ?? "—")
                        .font(.footnote.weight(.medium))
                }
            }

            if !autoFilled.isEmpty {
                Text("Your name\(autoFilled.count > 1 ? " and email" : "") fill in from your persona when you sign.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Text("Signing confirms you consent to the terms above and that your answers are true.")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.top, 2)

            if let signError {
                Label(signError, systemImage: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundColor(.red)
            }

            Button {
                wantsSign = true
            } label: {
                HStack {
                    if isSigning { ProgressView() }
                    Label(isSigning ? "Signing…" : "Consent & Sign", systemImage: "signature")
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isSigning)

            if askIndex > 0 {
                Button("Change my answers") {
                    withAnimation { askIndex = 0; answers = [:] }
                }
                .font(.footnote)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .agentGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var doneCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 52))
                .foregroundStyle(.green)
            Text("Consent recorded")
                .font(.title3.bold())
            Text("\(issuerName) has your signed consent and your answers.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Button("Done") { dismiss() }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .agentGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: Mechanics

    private func answerCurrent(_ value: String) {
        answers[toAsk[askIndex].key] = value
        answerText = ""
        withAnimation(.easeOut(duration: 0.25)) { askIndex += 1 }
    }

    private func submitTypedAnswer() {
        let value = answerText.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return }
        answerCurrent(value)
    }

    private func load() async {
        do {
            let signerDID = personaManager.activePersona()?.id ?? "anonymous"
            let doc = try await DocumentSigningService.fetchDocumentByAccessCode(code, signerDID: signerDID)
            let meta = doc.metadata ?? [:]
            var manifests: [VariableManifest] = []
            if let json = meta["consentVariables"],
               let data = json.data(using: .utf8),
               let objects = try? JSONDecoder().decode([VariableIndexObject].self, from: data) {
                manifests = objects.map(\.manifest)
            }
            await MainActor.run {
                document = doc
                consentText = meta["consentText"] ?? doc.displayTitle
                toAsk = manifests.filter { $0.resolvesFrom == nil }
                autoFilled = manifests.filter { $0.resolvesFrom != nil }
            }
        } catch {
            await MainActor.run {
                loadError = "Couldn't find a document for code \(code). \(error.localizedDescription)"
            }
        }
    }

    private func sign() async {
        guard let doc = document, let persona = personaManager.activePersona() else { return }
        await MainActor.run { isSigning = true; signError = nil }
        defer { Task { @MainActor in isSigning = false } }

        // Resolve the auto-fill slots from the persona the gate guaranteed.
        var finalAnswers = answers
        for manifest in autoFilled {
            switch manifest.resolvesFrom {
            case "NAME":          finalAnswers[manifest.key] = persona.name
            case "PRIVATE.EMAIL": finalAnswers[manifest.key] = persona.email ?? ""
            default: break
            }
        }

        do {
            let timestamp = ISO8601DateFormatter().string(from: Date())
            let signature = try SecureEnclaveKeyStore.sign(Data(doc.documentHash.utf8), for: persona.id)

            let answersData = try JSONSerialization.data(
                withJSONObject: finalAnswers,
                options: [.sortedKeys])
            let answersJSON = String(data: answersData, encoding: .utf8)

            _ = try await DocumentSignatureService.submitSignature(
                documentDID: doc.documentId,
                signerPersonaDID: persona.id,
                signatureBase64: Data(signature.derRepresentation).base64EncodedString(),
                timestamp: timestamp,
                documentHash: doc.documentHash,
                signerAnswers: answersJSON,
                baseURLString: ServerConfig.baseURL
            )
            await MainActor.run {
                withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { signed = true }
            }
        } catch {
            await MainActor.run {
                signError = "Could not sign. \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Notarization (witness with standing)

/// One journal entry — the notary's own sequential record, kept on the
/// notary's device exactly as the paper journal is the notary's property.
struct NotaryJournalEntry: Codable, Identifiable {
    struct SignerLine: Codable {
        let did: String
        let idMethod: String
    }
    let id: String
    let sequence: Int
    let date: String
    let actType: String
    let documentId: String
    let documentTitle: String
    let signers: [SignerLine]
    let certificateDocumentId: String?
}

final class NotaryJournalStore {
    static let shared = NotaryJournalStore()
    private let fileURL: URL

    private init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        fileURL = documents.appendingPathComponent("notaryJournal.json")
    }

    func load() -> [NotaryJournalEntry] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([NotaryJournalEntry].self, from: data)) ?? []
    }

    var nextSequence: Int { load().count + 1 }

    func append(_ entry: NotaryJournalEntry) {
        var all = load()
        all.append(entry)
        if let data = try? JSONEncoder().encode(all) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

/// "Notarize a Document": the notary is a signer whose signature asserts
/// WITNESSING, not agreement. The ceremony embeds the signature validator —
/// a paper notary attests to ink; this one attests to verified mathematics
/// plus physical presence. The certificate is a signed document responding
/// to the contract; the seal is the fingerprint of the notary's sealed
/// commission; the journal is a local sequential store.
struct NotarizeDocumentFlowView: View {
    @ObservedObject var personaManager: PersonaManager

    private struct SignerCheck: Identifiable {
        let id: String              // signer DID
        let role: String
        var verified: Bool?         // nil = could not check
        var appeared = true
        var idMethod = "Personal knowledge"
    }

    static let idMethods = ["Personal knowledge", "State ID shown", "Passport shown"]
    static let actTypes = ["Witnessed signing (jurat)", "Acknowledgment"]

    @State private var codeInput = ""
    @State private var isFetching = false
    @State private var fetchError: String?

    @State private var document: DocumentSigningService.PendingDocument?
    @State private var signerChecks: [SignerCheck] = []
    @State private var actType = actTypes[0]
    @State private var sealPackage: CredentialPackageRecord?
    @State private var availableSeals: [CredentialPackageRecord] = []

    @State private var isIssuing = false
    @State private var issueError: String?
    @State private var issuedEntry: NotaryJournalEntry?

    var body: some View {
        Form {
            if let issuedEntry {
                issuedSection(issuedEntry)
            } else if document != nil {
                ceremonySections
            } else {
                codeSection
            }

            journalSection
        }
        .navigationTitle("Notarize")
        .inlineNavigationTitle()
        .onAppear { availableSeals = CredentialPackageStore.shared.load() }
    }

    // MARK: Entry

    private var codeSection: some View {
        Section {
            HStack(spacing: 8) {
                Image(systemName: "number").foregroundColor(.secondary)
                TextField("Document code, e.g. 451-7892", text: $codeInput)
                    .autocorrectionDisabled(true)
                    .platformAutocapitalization(.never)
                    .onSubmit { Task { await fetchDocument() } }
                if isFetching {
                    ProgressView().scaleEffect(0.8)
                } else if !codeInput.trimmingCharacters(in: .whitespaces).isEmpty {
                    Button("Open") { Task { await fetchDocument() } }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                }
            }
            if let fetchError {
                Text(fetchError).font(.caption).foregroundColor(.red)
            }
        } header: {
            Text("The Document Being Signed")
        } footer: {
            Text("The parties sign first, in your presence. Then open their document here — each signature is verified cryptographically before you attest.")
        }
    }

    // MARK: Ceremony

    @ViewBuilder
    private var ceremonySections: some View {
        Section {
            LabeledContent("Document", value: document?.displayTitle ?? "")
            ForEach(signerChecks) { check in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        switch check.verified {
                        case .some(true):
                            Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                        case .some(false):
                            Image(systemName: "xmark.circle.fill").foregroundColor(.red)
                        case .none:
                            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                        }
                        Text(shortDID(check.id))
                            .font(.system(.footnote, design: .monospaced))
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Text(check.verified == true ? "Signature verifies cryptographically."
                         : check.verified == false ? "Signature FAILED verification — do not notarize this act."
                         : "Signature not independently checked.")
                        .font(.caption)
                        .foregroundColor(check.verified == false ? .red : .secondary)

                    Toggle("Appeared before me in person", isOn: binding(for: check.id, keyPath: \.appeared))
                        .font(.footnote)
                    if bindingValue(for: check.id, keyPath: \.appeared) {
                        Picker("Identified by", selection: binding(for: check.id, keyPath: \.idMethod)) {
                            ForEach(Self.idMethods, id: \.self) { Text($0) }
                        }
                        .font(.footnote)
                    }
                }
            }
        } header: {
            Text("Who Signed, and Who Appeared")
        } footer: {
            Text("Your certificate covers only the signers you confirm appeared before you.")
        }

        Section("The Act") {
            Picker("Act type", selection: $actType) {
                ForEach(Self.actTypes, id: \.self) { Text($0) }
            }
            .pickerStyle(.segmented)
        }

        Section {
            if availableSeals.isEmpty {
                Text("No sealed commission on this device. The certificate will state that the seal is self-asserted.")
                    .font(.footnote).foregroundColor(.secondary)
            } else {
                Picker("Seal", selection: $sealPackage) {
                    Text("None (self-asserted)").tag(CredentialPackageRecord?.none)
                    ForEach(availableSeals) { package in
                        Text(package.title).tag(Optional(package))
                    }
                }
            }
        } header: {
            Text("Your Seal")
        } footer: {
            Text("The digital stamp: the fingerprint of your sealed credential package (your commission), so anyone verifying this certificate can verify your standing too.")
        }

        Section {
            Button {
                Task { await issueCertificate() }
            } label: {
                HStack {
                    if isIssuing { ProgressView() }
                    Label(isIssuing ? "Signing certificate…" : "Sign Notarial Certificate",
                          systemImage: "checkmark.seal")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
            }
            .disabled(!canIssue)
        } footer: {
            Text("You are signing that you witnessed this act — not that you are a party to the document. The certificate and a journal entry are created together.")
        }

        if let issueError {
            Section {
                Label(issueError, systemImage: "xmark.circle.fill")
                    .font(.caption).foregroundColor(.red)
            }
        }
    }

    private var canIssue: Bool {
        guard !isIssuing, document != nil else { return false }
        let appeared = signerChecks.filter(\.appeared)
        guard !appeared.isEmpty else { return false }
        // A failed signature can never be notarized.
        return !appeared.contains { $0.verified == false }
    }

    // MARK: Journal

    private var journalSection: some View {
        let entries = NotaryJournalStore.shared.load()
        return Section {
            if entries.isEmpty {
                Text("No acts recorded yet.")
                    .font(.footnote).foregroundColor(.secondary)
            } else {
                ForEach(entries.reversed()) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("#\(entry.sequence) — \(entry.documentTitle)")
                            .font(.footnote.weight(.medium))
                        Text("\(entry.actType) · \(entry.signers.count) signer\(entry.signers.count == 1 ? "" : "s") · \(String(entry.date.prefix(10)))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        } header: {
            Text("Your Journal")
        } footer: {
            Text("Sequential, kept on this device — the journal is the notary's own record, as it always was.")
        }
    }

    private func issuedSection(_ entry: NotaryJournalEntry) -> some View {
        Section {
            Label("Certificate issued", systemImage: "checkmark.seal.fill")
                .font(.headline).foregroundColor(.green)
            Text("Journal entry #\(entry.sequence). The signed certificate has been sent to the parties' feeds.")
                .font(.footnote).foregroundColor(.secondary)
            Button("Notarize Another") {
                issuedEntry = nil
                document = nil
                signerChecks = []
                codeInput = ""
            }
        }
    }

    // MARK: Mechanics

    private func shortDID(_ did: String) -> String {
        did.count > 28 ? "\(did.prefix(16))…\(did.suffix(8))" : did
    }

    private func binding(for id: String, keyPath: WritableKeyPath<SignerCheck, Bool>) -> Binding<Bool> {
        Binding(
            get: { signerChecks.first(where: { $0.id == id })?[keyPath: keyPath] ?? false },
            set: { newValue in
                if let index = signerChecks.firstIndex(where: { $0.id == id }) {
                    signerChecks[index][keyPath: keyPath] = newValue
                }
            })
    }

    private func binding(for id: String, keyPath: WritableKeyPath<SignerCheck, String>) -> Binding<String> {
        Binding(
            get: { signerChecks.first(where: { $0.id == id })?[keyPath: keyPath] ?? "" },
            set: { newValue in
                if let index = signerChecks.firstIndex(where: { $0.id == id }) {
                    signerChecks[index][keyPath: keyPath] = newValue
                }
            })
    }

    private func bindingValue(for id: String, keyPath: KeyPath<SignerCheck, Bool>) -> Bool {
        signerChecks.first(where: { $0.id == id })?[keyPath: keyPath] ?? false
    }

    private func fetchDocument() async {
        guard let me = personaManager.activePersona() else { return }
        let code = codeInput.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !code.isEmpty else { return }
        await MainActor.run { isFetching = true; fetchError = nil }
        defer { Task { @MainActor in isFetching = false } }
        do {
            let doc = try await DocumentSigningService.fetchDocumentByAccessCode(code, signerDID: me.id)
            let status = try await DocumentSigningService.getSignatureStatus(documentId: doc.documentId)
            var checks: [SignerCheck] = []
            for signer in status.signatures where signer.hasSigned {
                var verified: Bool? = nil
                if let blob = signer.signature,
                   let key = await PersonaKeyResolver.publicKey(for: signer.signer) {
                    verified = PersonaKeyResolver.signatureVerifies(
                        publicKeyBase64: key,
                        signatureBase64: blob,
                        documentHash: signer.documentHash ?? doc.documentHash)
                }
                checks.append(SignerCheck(id: signer.signer, role: signer.role, verified: verified))
            }
            guard !checks.isEmpty else {
                await MainActor.run { fetchError = "No signatures on this document yet — the parties sign first, then you notarize." }
                return
            }
            await MainActor.run {
                document = doc
                signerChecks = checks
            }
        } catch {
            await MainActor.run { fetchError = "Couldn't open \(code). \(error.localizedDescription)" }
        }
    }

    private func issueCertificate() async {
        guard let doc = document, let notary = personaManager.activePersona() else { return }
        await MainActor.run { isIssuing = true; issueError = nil }
        defer { Task { @MainActor in isIssuing = false } }

        let timestamp = ISO8601DateFormatter().string(from: Date())
        let appeared = signerChecks.filter(\.appeared)
        let actLine = actType == Self.actTypes[0]
            ? "executed the attached document in my presence"
            : "acknowledged to me that they executed the attached document"
        let signerLines = appeared.map { "- \($0.id) (identified by: \($0.idMethod))" }
            .joined(separator: "\n")
        let sealLine = sealPackage.map {
            "Seal: sealed commission \"\($0.title)\", fingerprint \($0.packageHash.prefix(16))…"
        } ?? "Seal: self-asserted — no sealed commission referenced."

        let certificateText = """
        NOTARIAL CERTIFICATE

        On \(timestamp), the following persons appeared before me in person and \(actLine):

        \(signerLines)

        Document: \(doc.displayTitle) (\(doc.documentId))
        Document hash: \(doc.documentHash)
        Signatures cryptographically verified at the time of this act: \
        \(appeared.allSatisfy { $0.verified == true } ? "all" : "not all — see journal")

        Notary: \(notary.name) (\(notary.handle))
        Notary DID: \(notary.id)
        \(sealLine)

        I sign as witness to this act, not as a party to the document.
        """

        let appearedDIDs = appeared.map(\.id).sorted().joined(separator: ",")
        let canonical = "notarial-certificate|\(doc.documentId)|\(actType)|\(appearedDIDs)|\(notary.id)|\(timestamp)"

        do {
            let signature = try SecureEnclaveKeyStore.sign(Data(canonical.utf8), for: notary.id)
            let signatureB64 = Data(signature.derRepresentation).base64EncodedString()

            var signers: [DocumentMetadata451.SignerMetadata] =
                [.init(did: notary.id, role: "notary", displayName: notary.name)]
            // Address the certificate to the people it covers — it lands in
            // their feeds through the ordinary rails.
            signers.append(contentsOf: appeared.map { .init(did: $0.id, role: "reviewer") })

            var metadata = DocumentMetadata451(
                id: UUID().uuidString,
                title: "Notarial certificate — \(doc.displayTitle)",
                description: actType,
                type: "notarial-certificate",
                signers: signers
            )
            metadata.customFields = [
                "requestType": "notarial-certificate",
                "respondsTo": doc.documentId,
                "actType": actType,
                "appearedDIDs": appearedDIDs,
                "notaryDID": notary.id,
                "notaryName": notary.name,
                "notarySealFingerprint": sealPackage?.packageHash ?? "",
                "canonicalSignature": signatureB64,
                "certificateText": certificateText
            ]

            // The people who appeared are listed as participants so the certificate reaches
            // their To Sign feed, which is where this app's "sign to acknowledge receipt"
            // convention lives — SignDocumentView already renders notarial-certificate detail
            // for exactly that screen. The `witnesses` list would deliver the document and push
            // a notification but never surface it as signable, leaving that UI unreachable.
            //
            // Note this does mean the certificate reads as incomplete until they acknowledge.
            // Whether a notary's act should wait on the parties is a product question, not a
            // transport one, and is worth deciding separately.
            let body = try Server451DocumentEnvelope.make(
                content: certificateText,
                metadata: metadata,
                author: notary,
                accessRights: .privateRights,
                participants: appeared.map(\.id)
            )
            let response = try await DocumentSigningService.uploadDocument(
                documentData: body,
                originalFilename: "notarial-certificate.json",
                metadata: nil,
                useEmbeddedMetadata: true
            )

            let entry = NotaryJournalEntry(
                id: UUID().uuidString,
                sequence: NotaryJournalStore.shared.nextSequence,
                date: timestamp,
                actType: actType,
                documentId: doc.documentId,
                documentTitle: doc.displayTitle,
                signers: appeared.map { .init(did: $0.id, idMethod: $0.idMethod) },
                certificateDocumentId: response.documentId
            )
            NotaryJournalStore.shared.append(entry)

            await MainActor.run {
                withAnimation { issuedEntry = entry }
            }
        } catch {
            await MainActor.run {
                issueError = "Could not issue the certificate. \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Persona key resolution (shared by the verifiers)

/// A persona's public key from its on-chain creation block — client-side key
/// resolution, so verification never asks the server for a verdict.
enum PersonaKeyResolver {
    static func publicKey(for did: String) async -> String? {
        guard let encoded = did.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: ServerConfig.baseURL + "/api/blocks?signator=" + encoded) else { return nil }
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let blocks = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        for block in blocks {
            guard let payload = block["data"] as? [String: Any],
                  (payload["type"] as? String) == "persona",
                  let body = payload["payload"] as? [String: Any] else { continue }
            if let key = body["publicKeyBase64"] as? String { return key }
            if let key = body["publicKey"] as? String { return key }
        }
        return nil
    }

    /// Verifies a DER P-256 signature over a document hash, accepting both
    /// conventions in the codebase: signature over the hash STRING's UTF-8,
    /// and signature over the raw hash bytes.
    static func signatureVerifies(publicKeyBase64: String,
                                  signatureBase64: String,
                                  documentHash: String) -> Bool {
        guard let keyData = Data(base64Encoded: publicKeyBase64),
              let signatureData = Data(base64Encoded: signatureBase64),
              let key = try? P256.Signing.PublicKey(rawRepresentation: keyData),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: signatureData) else {
            return false
        }
        if key.isValidSignature(signature, for: Data(documentHash.utf8)) { return true }
        if let raw = Data(hexEncoded: documentHash),
           key.isValidSignature(signature, for: raw) { return true }
        return false
    }
}

extension Data {
    /// "a3f9…" → bytes; nil if not valid hex.
    init?(hexEncoded string: String) {
        let cleaned = string.trimmingCharacters(in: .whitespaces)
        guard cleaned.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(cleaned.count / 2)
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self = Data(bytes)
    }
}

// MARK: - Signature validation (anyone, any document, pure math)

/// "Validate a Human Signed a Document": fetch a document's signatures and
/// verify each one against the signer's on-chain key, client-side. Validation
/// is ex-post computation — no standing required, no new signature produced,
/// the authority is math. (Notarization is the opposite: an ex-ante witness
/// ADDING a signature, on the authority of their credential.)
struct SignatureValidateFlowView: View {
    @ObservedObject var personaManager: PersonaManager

    private struct CheckResult: Identifiable {
        let id = UUID()
        var text: String
        var state: State
        enum State { case running, pass, warn, fail }
    }

    @State private var codeInput = ""
    @State private var isValidating = false
    @State private var documentTitle: String?
    @State private var checks: [CheckResult] = []
    @State private var verdict: String?
    @State private var verdictGood = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Document access code", systemImage: "number")
                        .font(.subheadline.weight(.semibold))
                    HStack(spacing: 8) {
                        TextField("e.g. 451-7892", text: $codeInput)
                            .textFieldStyle(.plain)
                            .font(.title3.monospaced())
                            .autocorrectionDisabled(true)
                            .platformAutocapitalization(.never)
                            .onSubmit { Task { await validate() } }
                        Button {
                            Task { await validate() }
                        } label: {
                            Text("Validate")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(codeInput.trimmingCharacters(in: .whitespaces).isEmpty || isValidating)
                    }
                }
                .padding(14)
                .agentGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                if let documentTitle {
                    Text(documentTitle)
                        .font(.headline)
                }

                if !checks.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(checks) { check in
                            HStack(alignment: .top, spacing: 8) {
                                switch check.state {
                                case .running: ProgressView().controlSize(.mini)
                                case .pass: Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                                case .warn: Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                                case .fail: Image(systemName: "xmark.circle.fill").foregroundColor(.red)
                                }
                                Text(check.text)
                                    .font(.footnote)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(14)
                    .agentGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }

                if let verdict {
                    VStack(spacing: 10) {
                        Image(systemName: verdictGood ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(verdictGood ? .green : .orange)
                        Text(verdict)
                            .font(.subheadline.weight(.medium))
                            .multilineTextAlignment(.center)
                        Text("Verification ran on this device: each signature checked against the signer's on-chain public key. No one's word was taken for it.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(16)
                    .agentGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
            .padding(16)
        }
        .scrollDismissesKeyboard(.immediately)
        .background { AgentSurfaceBackdrop() }
        .navigationTitle("Validate Signatures")
        .inlineNavigationTitle()
    }

    @MainActor
    private func begin(_ text: String) {
        withAnimation(.easeOut(duration: 0.2)) {
            checks.append(CheckResult(text: text, state: .running))
        }
    }

    @MainActor
    private func settle(_ text: String, _ state: CheckResult.State) {
        guard var last = checks.last else { return }
        last.text = text
        last.state = state
        withAnimation(.easeOut(duration: 0.2)) { checks[checks.count - 1] = last }
    }

    private func validate() async {
        await MainActor.run {
            isValidating = true
            checks = []
            verdict = nil
            documentTitle = nil
        }
        defer { Task { @MainActor in isValidating = false } }

        let code = codeInput.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let signerDID = personaManager.activePersona()?.id ?? "anonymous"

        await begin("Fetching the document…")
        try? await Task.sleep(nanoseconds: 500_000_000)
        let doc: DocumentSigningService.PendingDocument
        do {
            doc = try await DocumentSigningService.fetchDocumentByAccessCode(code, signerDID: signerDID)
        } catch {
            await settle("No document found for \(code).", .fail)
            await MainActor.run { verdict = "Nothing to validate."; verdictGood = false }
            return
        }
        await settle("Found \"\(doc.displayTitle)\".", .pass)
        await MainActor.run { documentTitle = doc.displayTitle }

        await begin("Fetching its signatures…")
        let status: DocumentSigningService.SignatureStatus
        do {
            status = try await DocumentSigningService.getSignatureStatus(documentId: doc.documentId)
        } catch {
            await settle("Couldn't retrieve the signature set. \(error.localizedDescription)", .fail)
            await MainActor.run { verdict = "Signatures unavailable."; verdictGood = false }
            return
        }
        let signed = status.signatures.filter(\.hasSigned)
        await settle("\(signed.count) signature\(signed.count == 1 ? "" : "s") collected (\(status.signatures.count) signer\(status.signatures.count == 1 ? "" : "s") named).", signed.isEmpty ? .warn : .pass)

        var verified = 0
        var failed = 0
        var unchecked = 0

        for signer in signed {
            let shortDID = signer.signer.count > 24
                ? "\(signer.signer.prefix(14))…\(signer.signer.suffix(6))"
                : signer.signer
            await begin("Checking \(shortDID)\(signer.role.isEmpty ? "" : " (\(signer.role))")…")
            try? await Task.sleep(nanoseconds: 500_000_000)

            guard let signatureBlob = signer.signature else {
                unchecked += 1
                await settle("\(shortDID): marked signed, but no signature blob was returned — not independently checked.", .warn)
                continue
            }
            let hash = signer.documentHash ?? doc.documentHash
            guard let publicKey = await PersonaKeyResolver.publicKey(for: signer.signer) else {
                unchecked += 1
                await settle("\(shortDID): signer's public key couldn't be resolved — not independently checked.", .warn)
                continue
            }
            if PersonaKeyResolver.signatureVerifies(publicKeyBase64: publicKey,
                                                    signatureBase64: signatureBlob,
                                                    documentHash: hash) {
                verified += 1
                await settle("\(shortDID): signature VERIFIES over this document's hash.", .pass)
            } else {
                failed += 1
                await settle("\(shortDID): signature DOES NOT verify.", .fail)
            }
        }

        await MainActor.run {
            if signed.isEmpty {
                verdict = "No signatures to validate yet."
                verdictGood = false
            } else if failed > 0 {
                verdict = "\(failed) of \(signed.count) signatures FAILED verification. Do not rely on this document's signature set."
                verdictGood = false
            } else if verified == signed.count {
                verdict = "All \(verified) signature\(verified == 1 ? "" : "s") verify cryptographically against the signers' on-chain keys."
                verdictGood = true
            } else {
                verdict = "\(verified) verified, \(unchecked) could not be independently checked."
                verdictGood = verified > 0
            }
        }
    }
}

#Preview("Validate signatures") {
    NavigationStack {
        SignatureValidateFlowView(personaManager: PersonaManager())
    }
}

// MARK: - Sealed-package verification (the employer's side)

/// Sally shared her code in 2026; the package was sealed in 2018. This flow
/// does the checking CLIENT-SIDE — fetch by code, recompute the fingerprint,
/// verify her signature against her on-chain public key — so the verdict is
/// the verifier's own computation, not a server's say-so. The familiar
/// check-line theater, except every line is real cryptography.
struct CredentialVerifyFlowView: View {
    @ObservedObject var personaManager: PersonaManager

    private struct CheckResult: Identifiable {
        let id = UUID()
        var text: String
        var state: State
        enum State { case running, pass, warn, fail }
    }

    @State private var codeInput = ""
    @State private var isVerifying = false
    @State private var checks: [CheckResult] = []
    @State private var manifestText: String?
    @State private var sealedBy: String?
    @State private var sealedByName: String?
    @State private var sealedAt: String?
    @State private var verdict: String?
    @State private var verdictGood = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Code entry.
                VStack(alignment: .leading, spacing: 8) {
                    Label("The code they shared with you", systemImage: "number")
                        .font(.subheadline.weight(.semibold))
                    HStack(spacing: 8) {
                        TextField("e.g. 451-7892", text: $codeInput)
                            .textFieldStyle(.plain)
                            .font(.title3.monospaced())
                            .autocorrectionDisabled(true)
                            .platformAutocapitalization(.never)
                            .onSubmit { Task { await verify() } }
                        Button {
                            Task { await verify() }
                        } label: {
                            Text("Verify")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(codeInput.trimmingCharacters(in: .whitespaces).isEmpty || isVerifying)
                    }
                }
                .padding(14)
                .agentGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                // The verification, line by line.
                if !checks.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(checks) { check in
                            HStack(spacing: 8) {
                                switch check.state {
                                case .running: ProgressView().controlSize(.mini)
                                case .pass: Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                                case .warn: Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                                case .fail: Image(systemName: "xmark.circle.fill").foregroundColor(.red)
                                }
                                Text(check.text)
                                    .font(.footnote)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(14)
                    .agentGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }

                // The verdict.
                if let verdict {
                    VStack(spacing: 10) {
                        Image(systemName: verdictGood ? "checkmark.seal.fill" : "xmark.seal.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(verdictGood ? .green : .red)
                        Text(verdict)
                            .font(.subheadline.weight(.medium))
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(16)
                    .agentGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }

                // The attested contents, once verified.
                if let manifestText {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("What was sealed", systemImage: "text.quote")
                            .font(.subheadline.weight(.semibold))
                        Text(manifestText)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Artifact hashes above let you check any photos they share with you against the sealed package.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(14)
                    .agentGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
            .padding(16)
        }
        .scrollDismissesKeyboard(.immediately)
        .background { AgentSurfaceBackdrop() }
        .navigationTitle("Verify Credentials")
        .inlineNavigationTitle()
    }

    // MARK: The checks — each line is a real computation

    @MainActor
    private func begin(_ text: String) {
        withAnimation(.easeOut(duration: 0.2)) {
            checks.append(CheckResult(text: text, state: .running))
        }
    }

    @MainActor
    private func settle(_ text: String, _ state: CheckResult.State) {
        guard var last = checks.last else { return }
        last.text = text
        last.state = state
        withAnimation(.easeOut(duration: 0.2)) { checks[checks.count - 1] = last }
    }

    private func verify() async {
        await MainActor.run {
            isVerifying = true
            checks = []
            manifestText = nil
            verdict = nil
        }
        defer { Task { @MainActor in isVerifying = false } }

        let code = codeInput.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let signerDID = personaManager.activePersona()?.id ?? "anonymous"

        // 1 — fetch the sealed package.
        await begin("Fetching the sealed package…")
        try? await Task.sleep(nanoseconds: 500_000_000)
        let doc: DocumentSigningService.PendingDocument
        do {
            doc = try await DocumentSigningService.fetchDocumentByAccessCode(code, signerDID: signerDID)
        } catch {
            await settle("No package found for \(code).", .fail)
            await MainActor.run { verdict = "Nothing to verify — the code didn't resolve."; verdictGood = false }
            return
        }
        let meta = doc.metadata ?? [:]
        guard meta["requestType"] == "credential-package",
              let manifest = meta["manifestText"],
              let sealedHash = meta["packageHash"] else {
            await settle("Found a document, but it isn't a sealed credential package.", .fail)
            await MainActor.run { verdict = "This code doesn't point at a credential seal."; verdictGood = false }
            return
        }
        await settle("Found \"\(doc.displayTitle)\", sealed by \(meta["sealedByName"] ?? "unknown").", .pass)

        // 2 — recompute the fingerprint and compare to the seal.
        await begin("Recomputing the package fingerprint…")
        try? await Task.sleep(nanoseconds: 700_000_000)
        let recomputed = SHA256.hash(data: Data(manifest.utf8))
            .map { String(format: "%02x", $0) }.joined()
        if recomputed == sealedHash {
            await settle("Fingerprint matches the seal — the contents are byte-identical to what was sealed.", .pass)
        } else {
            await settle("Fingerprint DOES NOT match the seal — the contents differ from what was sealed.", .fail)
            await MainActor.run {
                verdict = "Do not rely on this package: it is not the one that was sealed."
                verdictGood = false
            }
            return
        }

        // 3 — verify the sealer's signature against their on-chain key.
        await begin("Checking the sealer's signature…")
        try? await Task.sleep(nanoseconds: 700_000_000)
        var signatureState: CheckResult.State = .warn
        var signatureLine = "Signature present, but the sealer's public key couldn't be resolved — signature not independently checked."
        if let sealSignature = meta["sealSignature"],
           let sealerDID = meta["sealedBy"],
           let publicKey = await fetchPublicKey(for: sealerDID) {
            if Self.verifySeal(publicKeyBase64: publicKey, packageHash: sealedHash, signatureBase64: sealSignature) {
                signatureState = .pass
                signatureLine = "Signature verifies against the sealer's on-chain key — this seal is theirs."
            } else {
                signatureState = .fail
                signatureLine = "Signature DOES NOT verify against the sealer's key."
            }
        }
        await settle(signatureLine, signatureState)
        if signatureState == .fail {
            await MainActor.run {
                verdict = "Do not rely on this package: the seal's signature failed verification."
                verdictGood = false
            }
            return
        }

        // 4 — the date.
        let sealedDate = meta["sealedAt"] ?? "an unrecorded date"
        await begin("Reading the seal date…")
        try? await Task.sleep(nanoseconds: 400_000_000)
        await settle("Sealed \(sealedDate).", .pass)

        await MainActor.run {
            manifestText = manifest
            sealedBy = meta["sealedBy"]
            sealedByName = meta["sealedByName"]
            sealedAt = sealedDate
            verdictGood = true
            verdict = "This package is byte-identical to what \(meta["sealedByName"] ?? "the sealer") sealed on \(sealedDate)."
                + (signatureState == .warn ? " (Signature not independently checked.)" : "")
        }
    }

    /// The sealer's public key from their on-chain persona block — the same
    /// source the delegation flow reads. Client-side key resolution: no
    /// server verification endpoint involved.
    private func fetchPublicKey(for did: String) async -> String? {
        guard let encoded = did.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: ServerConfig.baseURL + "/api/blocks?signator=" + encoded) else { return nil }
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let blocks = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        for block in blocks {
            guard let payload = block["data"] as? [String: Any],
                  (payload["type"] as? String) == "persona",
                  let body = payload["payload"] as? [String: Any] else { continue }
            if let key = body["publicKeyBase64"] as? String { return key }
            if let key = body["publicKey"] as? String { return key }
        }
        return nil
    }

    static func verifySeal(publicKeyBase64: String, packageHash: String, signatureBase64: String) -> Bool {
        guard let keyData = Data(base64Encoded: publicKeyBase64),
              let signatureData = Data(base64Encoded: signatureBase64),
              let key = try? P256.Signing.PublicKey(rawRepresentation: keyData),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: signatureData) else {
            return false
        }
        return key.isValidSignature(signature, for: Data(packageHash.utf8))
    }
}

#Preview("Verify credentials") {
    NavigationStack {
        CredentialVerifyFlowView(personaManager: PersonaManager())
    }
}

#Preview("Consent form") {
    NavigationStack {
        ConsentFormFlowView(personaManager: PersonaManager())
    }
}

// MARK: - Credential packages (sealed self-attestation)

/// One attested credential: Sally's statement plus, optionally, the photo of
/// the paper that backs it. The artifact's hash is inside the manifest, so
/// sealing the manifest seals the artifact.
struct CredentialPackageItem: Codable, Identifiable, Hashable {
    let id: String
    var statement: String
    var imageFileName: String?
    var imageSHA256: String?
}

/// A sealed package: the manifest and signature, the local artifacts, and the
/// public seal (ledger proof). Content stays on this device until shared.
struct CredentialPackageRecord: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let createdAt: String
    let personaDID: String
    let personaName: String
    let manifestText: String
    let packageHash: String
    let signatureBase64: String
    let documentId: String?
    let ledgerProof: String?
    let accessCode: String?
    let items: [CredentialPackageItem]
}

/// Local store: index.json + artifact images under Documents/CredentialPackages.
final class CredentialPackageStore {
    static let shared = CredentialPackageStore()
    private let baseDirectory: URL
    private let indexURL: URL

    private init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        baseDirectory = documents.appendingPathComponent("CredentialPackages", isDirectory: true)
        indexURL = baseDirectory.appendingPathComponent("index.json")
        try? FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
    }

    func load() -> [CredentialPackageRecord] {
        guard let data = try? Data(contentsOf: indexURL) else { return [] }
        return (try? JSONDecoder().decode([CredentialPackageRecord].self, from: data)) ?? []
    }

    func append(_ record: CredentialPackageRecord) {
        var all = load()
        all.append(record)
        if let data = try? JSONEncoder().encode(all) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }

    /// Saves an artifact image for a package; returns its file name.
    func saveImage(_ data: Data, packageId: String) -> String? {
        let dir = baseDirectory.appendingPathComponent(packageId, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = "\(UUID().uuidString).jpg"
        do {
            try data.write(to: dir.appendingPathComponent(name), options: .atomic)
            return name
        } catch { return nil }
    }

    func imageURL(packageId: String, fileName: String) -> URL {
        baseDirectory.appendingPathComponent(packageId, isDirectory: true)
            .appendingPathComponent(fileName)
    }
}

/// "Sign and Submit Credentials": the entry lists existing sealed packages
/// and composes new ones. Content is private — the only public artifact is
/// the seal (package hash + timestamp), which is what lets a 2018 package
/// reinforce a 2026 job application.
struct CredentialSealFlowView: View {
    @ObservedObject var personaManager: PersonaManager
    @State private var records: [CredentialPackageRecord] = []

    var body: some View {
        List {
            Section {
                NavigationLink {
                    CredentialComposerView(personaManager: personaManager, onSealed: reload)
                } label: {
                    Label("Seal a New Package", systemImage: "plus.circle.fill")
                        .font(.subheadline.weight(.semibold))
                }
            } footer: {
                Text("Your credentials stay on this device. Only the seal — a fingerprint and a date — becomes public, so years later you can prove the package hasn't changed since you sealed it.")
            }

            if !records.isEmpty {
                Section("Sealed Packages") {
                    ForEach(records.reversed()) { record in
                        NavigationLink {
                            CredentialPackageDetailView(record: record)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(record.title)
                                    .font(.subheadline.weight(.medium))
                                Text("Sealed \(friendlyDate(record.createdAt)) · \(record.items.count) item\(record.items.count == 1 ? "" : "s")")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Credentials")
        .inlineNavigationTitle()
        .onAppear(perform: reload)
    }

    private func reload() { records = CredentialPackageStore.shared.load() }

    private func friendlyDate(_ iso: String) -> String {
        guard let date = ISO8601DateFormatter().date(from: iso) else { return iso }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

/// Composer: attestation lines + optional artifact photos → sign → seal.
struct CredentialComposerView: View {
    @ObservedObject var personaManager: PersonaManager
    var onSealed: () -> Void
    @Environment(\.dismiss) private var dismiss

    private struct DraftItem: Identifiable {
        let id = UUID()
        var statement: String
        var imageData: Data?
    }

    @State private var title = ""
    @State private var items: [DraftItem] = []
    @State private var newStatement = ""
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var pickedData: Data?

    @State private var isSealing = false
    @State private var errorMessage: String?
    @State private var sealed: CredentialPackageRecord?

    var body: some View {
        Group {
            if let sealed {
                CredentialPackageDetailView(record: sealed, justSealed: true)
            } else {
                composer
            }
        }
        .navigationTitle("Seal Credentials")
        .inlineNavigationTitle()
    }

    private var composer: some View {
        Form {
            Section {
                TextField("e.g. Education & Licenses", text: $title)
            } header: {
                Text("Package Name")
            }

            Section {
                ForEach(items) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.statement).font(.subheadline)
                            if item.imageData != nil {
                                Label("Artifact attached", systemImage: "photo")
                                    .font(.caption).foregroundColor(.secondary)
                            }
                        }
                    }
                }
                .onDelete { items.remove(atOffsets: $0) }

                VStack(alignment: .leading, spacing: 8) {
                    TextField("e.g. BS, University of Minnesota, 2009", text: $newStatement)
                    HStack {
                        PhotosPicker(selection: $pickedPhoto, matching: .images) {
                            Label(pickedData == nil ? "Attach photo" : "Photo attached ✓",
                                  systemImage: "photo.badge.plus")
                                .font(.footnote)
                        }
                        Spacer()
                        Button {
                            addItem()
                        } label: {
                            Label("Add", systemImage: "plus.circle")
                                .font(.subheadline)
                        }
                        .disabled(newStatement.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            } header: {
                Text("Credentials")
            } footer: {
                Text("One line per credential, in your words, with the paper's photo if you have it. You are attesting these are genuine and yours.")
            }

            Section {
                Button {
                    Task { await seal() }
                } label: {
                    HStack {
                        if isSealing { ProgressView() }
                        Text(isSealing ? "Sealing…" : "Sign & Seal")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(items.isEmpty || title.trimmingCharacters(in: .whitespaces).isEmpty || isSealing)
            } footer: {
                Text("Signing binds this attestation to your persona, permanently. The package stays private; only its fingerprint and today's date are recorded publicly.")
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "xmark.circle.fill")
                        .font(.caption).foregroundColor(.red)
                }
            }
        }
        .onChange(of: pickedPhoto) { _, item in
            guard let item else { return }
            Task {
                pickedData = try? await item.loadTransferable(type: Data.self)
            }
        }
    }

    private func addItem() {
        items.append(DraftItem(
            statement: newStatement.trimmingCharacters(in: .whitespaces),
            imageData: pickedData))
        newStatement = ""
        pickedPhoto = nil
        pickedData = nil
    }

    private func seal() async {
        guard let persona = personaManager.activePersona() else {
            errorMessage = "No active persona to seal as."
            return
        }
        await MainActor.run { isSealing = true; errorMessage = nil }
        defer { Task { @MainActor in isSealing = false } }

        let packageId = UUID().uuidString
        let createdAt = ISO8601DateFormatter().string(from: Date())

        // Persist artifacts locally and hash them; the hashes go INSIDE the
        // manifest, so sealing the manifest seals the artifacts.
        var packageItems: [CredentialPackageItem] = []
        var manifestLines: [String] = []
        for (index, item) in items.enumerated() {
            var fileName: String?
            var hashHex: String?
            if let data = item.imageData {
                fileName = CredentialPackageStore.shared.saveImage(data, packageId: packageId)
                hashHex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
            packageItems.append(CredentialPackageItem(
                id: UUID().uuidString, statement: item.statement,
                imageFileName: fileName, imageSHA256: hashHex))
            manifestLines.append("\(index + 1). \(item.statement)"
                + (hashHex.map { " [artifact sha256: \($0)]" } ?? ""))
        }

        let manifest = """
        CREDENTIAL PACKAGE — \(title.trimmingCharacters(in: .whitespaces))

        Sealed by: \(persona.name) (\(persona.handle))
        Persona DID: \(persona.id)
        Date: \(createdAt)

        ATTESTATION
        I attest that the credentials listed below are genuine and mine.

        \(manifestLines.joined(separator: "\n"))
        """

        let packageHash = SHA256.hash(data: Data(manifest.utf8))
            .map { String(format: "%02x", $0) }.joined()

        do {
            // The seal: her signature over the package hash.
            let signature = try SecureEnclaveKeyStore.sign(Data(packageHash.utf8), for: persona.id)

            // Submit the manifest (not the artifacts — those never leave the
            // device until she shares) as a private document; the upload's
            // ledger proof is the public timestamp.
            var metadata = DocumentMetadata451(
                id: packageId,
                title: title.trimmingCharacters(in: .whitespaces),
                description: "Sealed credential package — self-attested",
                type: "credential-package",
                signers: [.init(did: persona.id, role: "author", displayName: persona.name)]
            )
            metadata.accessrights = "private"
            // The seal carries everything a verifier needs to check it
            // client-side: manifest, hash, signature, sealer, date. No
            // server-side "verify" endpoint — distributed by construction.
            metadata.customFields = [
                "requestType": "credential-package",
                "packageHash": packageHash,
                "sealedBy": persona.id,
                "sealedByName": persona.name,
                "sealedAt": createdAt,
                "sealSignature": Data(signature.derRepresentation).base64EncodedString(),
                "manifestText": manifest
            ]

            // Self-attested and self-addressed: nobody else is named, so there is no party
            // list and requiredSignatures stays at the sealer alone.
            let body = try Server451DocumentEnvelope.make(
                content: manifest,
                metadata: metadata,
                author: persona,
                accessRights: .privateRights
            )
            let response = try await DocumentSigningService.uploadDocument(
                documentData: body,
                originalFilename: "credential-package.json",
                metadata: nil,
                useEmbeddedMetadata: true
            )

            let record = CredentialPackageRecord(
                id: packageId,
                title: title.trimmingCharacters(in: .whitespaces),
                createdAt: createdAt,
                personaDID: persona.id,
                personaName: persona.name,
                manifestText: manifest,
                packageHash: packageHash,
                signatureBase64: Data(signature.derRepresentation).base64EncodedString(),
                documentId: response.documentId,
                ledgerProof: response.ledgerProofEntryID,
                accessCode: response.accessCode,
                items: packageItems
            )
            CredentialPackageStore.shared.append(record)
            onSealed()
            await MainActor.run {
                withAnimation { sealed = record }
            }
        } catch {
            await MainActor.run {
                errorMessage = "Could not seal the package. \(error.localizedDescription)"
            }
        }
    }
}

/// A sealed package: what's in it, what's public about it, and how to share it.
struct CredentialPackageDetailView: View {
    let record: CredentialPackageRecord
    var justSealed = false

    private var fingerprint: String {
        let head = record.packageHash.prefix(16)
        return head.enumerated().map { index, char in
            index > 0 && index % 4 == 0 ? " \(char)" : String(char)
        }.joined()
    }

    var body: some View {
        List {
            if justSealed {
                Section {
                    Label("Sealed", systemImage: "checkmark.seal.fill")
                        .font(.headline).foregroundColor(.green)
                    Text("Nothing is public except the seal — the fingerprint and today's date. The package itself stays on this device until you share it.")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }

            Section("The Seal (Public)") {
                LabeledContent("Fingerprint", value: fingerprint.uppercased())
                    .font(.system(.footnote, design: .monospaced))
                LabeledContent("Sealed", value: record.createdAt)
                if let ledgerProof = record.ledgerProof, !ledgerProof.isEmpty {
                    LabeledContent("Ledger entry", value: ledgerProof)
                        .lineLimit(1).truncationMode(.middle)
                }
            }

            Section("Contents (Private, On This Device)") {
                ForEach(record.items) { item in
                    HStack(alignment: .top, spacing: 10) {
                        if let fileName = item.imageFileName {
                            CredentialArtifactThumbnail(
                                url: CredentialPackageStore.shared.imageURL(
                                    packageId: record.id, fileName: fileName))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.statement).font(.subheadline)
                            if item.imageSHA256 != nil {
                                Text("Artifact sealed into the package")
                                    .font(.caption2).foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }

            Section {
                if let code = record.accessCode {
                    ShareLink(item: "View my sealed credential package in Signator with code \(code). Sealed \(record.createdAt); fingerprint \(record.packageHash.prefix(16)).") {
                        Label("Share With Someone", systemImage: "square.and.arrow.up")
                    }
                } else {
                    Text("No access code was minted for this package — share the fingerprint directly.")
                        .font(.footnote).foregroundColor(.secondary)
                }
            } footer: {
                Text("Whoever you share with can verify the package matches the seal — proving these credentials existed, unchanged, since \(record.createdAt.prefix(10)).")
            }
        }
        .navigationTitle(record.title)
        .inlineNavigationTitle()
    }
}

/// Small local-file image thumbnail for a sealed artifact.
struct CredentialArtifactThumbnail: View {
    let url: URL

    var body: some View {
        #if canImport(UIKit)
        if let image = UIImage(contentsOfFile: url.path) {
            Image(uiImage: image)
                .resizable().scaledToFill()
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        #else
        if let image = NSImage(contentsOf: url) {
            Image(nsImage: image)
                .resizable().scaledToFill()
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        #endif
    }
}

// MARK: - Attestations (review-and-sign, no input)

/// One signed attestation, kept locally: what was acknowledged, as whom, when.
struct AttestationRecord: Codable, Identifiable {
    let id: String
    let actionID: String
    let title: String
    let statement: String
    let personaDID: String
    let personaName: String
    let signedAt: String            // ISO 8601
    let signatureBase64: String     // DER P-256 over "attestation|did|date|statement"
}

/// Append-only local log of signed attestations (JSON in Documents).
final class AttestationStore {
    static let shared = AttestationStore()
    private let fileURL: URL

    private init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        fileURL = documents.appendingPathComponent("attestations.json")
    }

    func load() -> [AttestationRecord] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([AttestationRecord].self, from: data)) ?? []
    }

    func count(forActionID actionID: String) -> Int {
        load().filter { $0.actionID == actionID }.count
    }

    func append(_ record: AttestationRecord) {
        var all = load()
        all.append(record)
        if let data = try? JSONEncoder().encode(all) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

/// The shared flow for `.attest` actions — the ones with nothing to fill in.
/// The whole interaction is review → sign: the statement, the signer, and the
/// moment are laid out; one tap signs the statement with the persona's key
/// and keeps a local record.
struct AttestationFlowView: View {
    let action: SignatorAction
    @ObservedObject var personaManager: PersonaManager
    @Environment(\.dismiss) private var dismiss

    @State private var isSigning = false
    @State private var signedRecord: AttestationRecord?
    @State private var errorMessage: String?
    @State private var priorCount = 0

    private var statement: String {
        action.attestationStatement ?? "I acknowledge and sign this statement."
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                // Header.
                ZStack {
                    Circle().fill(action.tint.opacity(0.15)).frame(width: 84, height: 84)
                    Image(systemName: action.systemImage)
                        .font(.system(size: 36))
                        .foregroundStyle(action.tint)
                }
                Text(action.title)
                    .font(.title3.bold())
                    .multilineTextAlignment(.center)

                if let record = signedRecord {
                    signedCard(record)
                } else {
                    statementCard
                    detailsCard
                    if priorCount > 0 {
                        Text("You've signed this \(priorCount) time\(priorCount == 1 ? "" : "s") before on this device.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    if let errorMessage {
                        Label(errorMessage, systemImage: "xmark.circle.fill")
                            .font(.caption).foregroundColor(.red)
                    }
                    Button {
                        Task { await sign() }
                    } label: {
                        HStack {
                            if isSigning { ProgressView().tint(.white) }
                            Label("\(action.actionLabel) & Sign", systemImage: "signature")
                                .font(.subheadline.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isSigning)
                }
            }
            .padding(16)
        }
        .background { AgentSurfaceBackdrop() }
        .navigationTitle("Review & Sign")
        .inlineNavigationTitle()
        .onAppear { priorCount = AttestationStore.shared.count(forActionID: action.id) }
    }

    private var statementCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Statement you are signing", systemImage: "text.quote")
                .font(.subheadline.weight(.semibold))
            Text(statement)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .agentGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var detailsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            let persona = personaManager.activePersona()
            HStack {
                Label("Signing as", systemImage: "person.crop.circle")
                    .font(.footnote).foregroundColor(.secondary)
                Spacer()
                Text(persona?.name ?? "No persona")
                    .font(.footnote.weight(.medium))
            }
            HStack {
                Label("When", systemImage: "clock")
                    .font(.footnote).foregroundColor(.secondary)
                Spacer()
                Text("The exact moment is recorded when you sign")
                    .font(.footnote)
            }
        }
        .padding(14)
        .agentGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func signedCard(_ record: AttestationRecord) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 52))
                .foregroundStyle(.green)
            Text("Signed")
                .font(.title3.bold())
            Text(record.statement)
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            VStack(spacing: 6) {
                LabeledContent("As", value: record.personaName)
                LabeledContent("At", value: record.signedAt)
                LabeledContent("Signature", value: fingerprint(of: record))
                    .font(.system(.footnote, design: .monospaced))
            }
            .font(.footnote)
            Text("A record of this attestation is saved on this device.")
                .font(.caption)
                .foregroundColor(.secondary)
            Button("Done") { dismiss() }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity)
        .padding(20)
        .agentGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func fingerprint(of record: AttestationRecord) -> String {
        guard let data = Data(base64Encoded: record.signatureBase64) else { return "—" }
        let digest = SHA256.hash(data: data)
        return digest.prefix(6).map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    private func sign() async {
        guard let persona = personaManager.activePersona() else {
            errorMessage = "No active persona to sign as."
            return
        }
        await MainActor.run { isSigning = true; errorMessage = nil }
        defer { Task { @MainActor in isSigning = false } }

        let signedAt = ISO8601DateFormatter().string(from: Date())
        let message = "attestation|\(persona.id)|\(signedAt)|\(statement)"
        do {
            let signature = try SecureEnclaveKeyStore.sign(Data(message.utf8), for: persona.id)
            let record = AttestationRecord(
                id: UUID().uuidString,
                actionID: action.id,
                title: action.title,
                statement: statement,
                personaDID: persona.id,
                personaName: persona.name,
                signedAt: signedAt,
                signatureBase64: Data(signature.derRepresentation).base64EncodedString()
            )
            AttestationStore.shared.append(record)
            await MainActor.run {
                withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { signedRecord = record }
            }
        } catch {
            await MainActor.run {
                errorMessage = "Could not sign. \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Milestone contract (two parties + appointed verifier)

/// One milestone: a titled paragraph with a measurement and a payout. The
/// completion slot is filled LATER, by the verifier, one signed verdict at a
/// time — the contract's variables close over months, not at signing.
struct MilestoneSpec: Codable, Identifiable {
    var id: String
    var title: String
    var detail: String
    var measurement: String
    var payout: String
}

/// Party A drafts the contract: milestones, party B, and the verifier — the
/// *appointed attestor*, whose authority over these milestones comes from
/// being named inside the instrument all three sign. Publishing sends
/// signature requests to B (contracting party) and V (accepting appointment).
struct MilestoneContractComposerView: View {
    @ObservedObject var personaManager: PersonaManager

    @State private var projectTitle = ""
    @State private var milestones: [MilestoneSpec] = []
    @State private var newTitle = ""
    @State private var newDetail = ""
    @State private var newMeasurement = ""
    @State private var newPayout = ""

    // Party B and the verifier, resolved from the directory.
    @State private var partyBInput = ""
    @State private var partyB: PersonaResolvedProfile?
    @State private var verifierInput = ""
    @State private var verifier: PersonaResolvedProfile?
    @State private var resolving = false

    @State private var isPublishing = false
    @State private var errorMessage: String?
    @State private var publishedId: String?
    @State private var publishedCode: String?

    var body: some View {
        Group {
            if publishedId != nil {
                doneScreen
            } else {
                composer
            }
        }
        .navigationTitle("Milestone Contract")
        .inlineNavigationTitle()
    }

    private var composer: some View {
        Form {
            Section("Project") {
                TextField("e.g. Backyard Deck — Phase 1", text: $projectTitle)
            }

            partySection(header: "Other Party",
                         footer: "The persona on the other side of the contract.",
                         input: $partyBInput, resolved: $partyB)

            partySection(header: "Verifier (Appointed by Both)",
                         footer: "The independent third party. Their authority to sign milestones complete comes from being named in this contract — all three of you sign it, including the verifier accepting the appointment.",
                         input: $verifierInput, resolved: $verifier)

            Section {
                ForEach(milestones) { milestone in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(milestone.title).font(.subheadline.weight(.medium))
                            Spacer()
                            Text(milestone.payout).font(.subheadline).foregroundColor(.secondary)
                        }
                        if !milestone.measurement.isEmpty {
                            Text(milestone.measurement).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
                .onDelete { milestones.remove(atOffsets: $0) }

                VStack(alignment: .leading, spacing: 8) {
                    TextField("Milestone title, e.g. Framing complete", text: $newTitle)
                    TextField("What must be true (a paragraph is fine)", text: $newDetail, axis: .vertical)
                        .lineLimit(2...4)
                        .font(.footnote)
                    HStack {
                        TextField("Measurement, e.g. 500 sq ft", text: $newMeasurement)
                            .font(.footnote)
                        TextField("Payout, e.g. $12,500", text: $newPayout)
                            .font(.footnote)
                    }
                    Button {
                        addMilestone()
                    } label: {
                        Label("Add Milestone", systemImage: "plus.circle")
                            .font(.subheadline)
                    }
                    .disabled(newTitle.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: {
                Text("Milestones (\(milestones.count))")
            } footer: {
                Text("Each milestone's completion is signed later by the verifier — complete or not complete, one verdict at a time.")
            }

            Section {
                Button {
                    Task { await publish() }
                } label: {
                    HStack {
                        if isPublishing { ProgressView() }
                        Text(isPublishing ? "Publishing…" : "Publish & Request Signatures")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(!canPublish)
            } footer: {
                Text("The contract lands in the other party's and the verifier's To Sign feeds. It takes effect when all three signatures are on it.")
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "xmark.circle.fill")
                        .font(.caption).foregroundColor(.red)
                }
            }
        }
    }

    @ViewBuilder
    private func partySection(header: String, footer: String,
                              input: Binding<String>,
                              resolved: Binding<PersonaResolvedProfile?>) -> some View {
        Section {
            TextField("DID or handle", text: input)
                .autocorrectionDisabled()
                .platformAutocapitalization(.never)
                .onChange(of: input.wrappedValue) { _, _ in resolved.wrappedValue = nil }
            if let profile = resolved.wrappedValue {
                Label(profile.displayName, systemImage: "checkmark.circle.fill")
                    .foregroundColor(.green)
                    .font(.subheadline)
            } else if !input.wrappedValue.isEmpty {
                Button("Look Up") {
                    Task { await resolve(input.wrappedValue, into: resolved) }
                }
                .disabled(resolving)
            }
        } header: {
            Text(header)
        } footer: {
            Text(footer).font(.footnote)
        }
    }

    private var canPublish: Bool {
        !projectTitle.trimmingCharacters(in: .whitespaces).isEmpty
            && !milestones.isEmpty
            && partyB != nil
            && verifier != nil
            && partyB?.did != verifier?.did
            && !isPublishing
    }

    private func addMilestone() {
        milestones.append(MilestoneSpec(
            id: "m\(milestones.count + 1)",
            title: newTitle.trimmingCharacters(in: .whitespaces),
            detail: newDetail.trimmingCharacters(in: .whitespaces),
            measurement: newMeasurement.trimmingCharacters(in: .whitespaces),
            payout: newPayout.trimmingCharacters(in: .whitespaces)))
        newTitle = ""; newDetail = ""; newMeasurement = ""; newPayout = ""
    }

    private func resolve(_ text: String, into slot: Binding<PersonaResolvedProfile?>) async {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        await MainActor.run { resolving = true; errorMessage = nil }
        defer { Task { @MainActor in resolving = false } }
        let resolver = PersonaResolver(baseURLString: ServerConfig.baseURL, personaManager: personaManager)
        do {
            let profile = try await resolver.resolveString(input)
            await MainActor.run { slot.wrappedValue = profile }
        } catch {
            await MainActor.run { errorMessage = "No persona found for \"\(input)\"." }
        }
    }

    private func publish() async {
        guard let issuer = personaManager.activePersona(),
              let partyB, let verifier else { return }
        await MainActor.run { isPublishing = true; errorMessage = nil }
        defer { Task { @MainActor in isPublishing = false } }

        let title = projectTitle.trimmingCharacters(in: .whitespaces)
        let clientId = UUID().uuidString

        let milestoneSections = milestones.map { m in
            """
            MILESTONE \(m.id.uppercased()): \(m.title)
            \(m.detail)
            Measurement: \(m.measurement.isEmpty ? "—" : m.measurement)
            Payout on completion: \(m.payout.isEmpty ? "—" : m.payout)
            Completion: to be signed by the appointed verifier (complete / not complete).
            """
        }.joined(separator: "\n\n")

        let contractText = """
        MILESTONE CONTRACT — \(title)

        Party A: \(issuer.name) (\(issuer.handle))
        Party B: \(partyB.displayName)
        Appointed verifier: \(verifier.displayName) (\(verifier.did))

        The parties agree to the milestones below. Both parties appoint the
        verifier named above as the sole judge of milestone completion; the
        verifier's signature on this contract accepts that appointment. Each
        milestone's completion or non-completion is recorded as a signed
        verdict by the verifier, attached to this contract.

        \(milestoneSections)
        """

        var metadata = DocumentMetadata451(
            id: clientId,
            title: title,
            description: "Milestone contract — \(milestones.count) milestones, verifier-appointed",
            type: "milestone-contract",
            signers: [
                .init(did: issuer.id, role: "contractParty", displayName: issuer.name),
                .init(did: partyB.did, role: "contractParty", displayName: partyB.displayName),
                .init(did: verifier.did, role: "notary", displayName: verifier.displayName),
            ]
        )
        var custom: [String: String] = [
            "requestType": "milestone-contract",
            "verifierDID": verifier.did,
            "verifierName": verifier.displayName,
            "partyADID": issuer.id,
            "partyBDID": partyB.did,
            "contractText": contractText
        ]
        if let milestonesData = try? JSONEncoder().encode(milestones),
           let milestonesJSON = String(data: milestonesData, encoding: .utf8) {
            custom["milestones"] = milestonesJSON
        }
        metadata.customFields = custom

        do {
            // Both lists are required signatures, and sending them is the whole point: without
            // them the server published this with requiredSignatures: 1, so the contract
            // completed the instant its author signed and neither the other party nor the
            // appointed verifier was ever waited on.
            let body = try Server451DocumentEnvelope.make(
                content: contractText,
                metadata: metadata,
                author: issuer,
                accessRights: .privateRights,
                participants: [partyB.did],
                verifiers: [verifier.did]
            )
            let response = try await DocumentSigningService.uploadDocument(
                documentData: body,
                originalFilename: "milestone-contract.json",
                metadata: nil,
                useEmbeddedMetadata: true
            )

            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("contract-\(UUID().uuidString).txt")
            try? contractText.write(to: tmp, atomically: true, encoding: .utf8)
            if let saved = try? InitiatedSigningStore.shared.copyDocumentToStore(
                sourceURL: tmp, documentUUID: response.documentId,
                version: "1", contentType: "text/plain") {
                InitiatedSigningStore.shared.append(InitiatedSigningRecord(
                    id: UUID().uuidString,
                    documentUUID: response.documentId,
                    version: "1",
                    title: title,
                    originalFilename: "milestone-contract.txt",
                    savedFilePath: saved.relativePath,
                    fileSize: Int64(contractText.utf8.count),
                    contentType: "text/plain",
                    createdAt: ISO8601DateFormatter().string(from: Date()),
                    metadata: ["requestType": "milestone-contract"],
                    contractParties: [issuer.name, partyB.displayName],
                    authors: [issuer.name],
                    accessCode: response.accessCode
                ))
            }

            await MainActor.run {
                publishedId = response.documentId
                publishedCode = response.accessCode
            }
        } catch {
            await MainActor.run {
                errorMessage = "Could not publish the contract. \(error.localizedDescription)"
            }
        }
    }

    private var doneScreen: some View {
        List {
            Section {
                Label("Contract published", systemImage: "checkmark.seal.fill")
                    .font(.headline).foregroundColor(.green)
                Text("Signature requests are in \(partyB?.displayName ?? "the other party")'s and \(verifier?.displayName ?? "the verifier")'s To Sign feeds. The contract takes effect when all three signatures are on it.")
                    .font(.footnote).foregroundColor(.secondary)
            }
            Section("Contract") {
                LabeledContent("Milestones", value: "\(milestones.count)")
                if let publishedCode {
                    LabeledContent("Access code", value: publishedCode)
                }
                if let publishedId {
                    LabeledContent("Document", value: publishedId)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
        }
    }
}

// MARK: - Milestone verdicts (the appointed verifier's side)

/// A verifier appointment, recorded LOCALLY the moment the verifier signs the
/// contract — the verifier's own truth about which contracts named them.
/// Distributed by construction: no server list of "my appointments" exists.
struct VerifierAppointment: Codable, Identifiable {
    let id: String              // the contract's document id
    let title: String
    let milestonesJSON: String
    let partyADID: String
    let partyBDID: String
    let acceptedAt: String

    var milestones: [MilestoneSpec] {
        guard let data = milestonesJSON.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([MilestoneSpec].self, from: data)) ?? []
    }
}

final class VerifierAppointmentStore {
    static let shared = VerifierAppointmentStore()
    private let fileURL: URL

    private init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        fileURL = documents.appendingPathComponent("verifierAppointments.json")
    }

    func load() -> [VerifierAppointment] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([VerifierAppointment].self, from: data)) ?? []
    }

    func append(_ appointment: VerifierAppointment) {
        var all = load()
        guard !all.contains(where: { $0.id == appointment.id }) else { return }
        all.append(appointment)
        if let data = try? JSONEncoder().encode(all) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

/// A verdict the verifier issued, recorded locally alongside the published
/// verdict document.
struct MilestoneVerdictRecord: Codable, Identifiable {
    let id: String
    let contractId: String
    let milestoneId: String
    let milestoneTitle: String
    let complete: Bool
    let measurement: String
    let note: String
    let signedAt: String
    let signatureBase64: String
    let verdictDocumentId: String?
}

final class MilestoneVerdictStore {
    static let shared = MilestoneVerdictStore()
    private let fileURL: URL

    private init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        fileURL = documents.appendingPathComponent("milestoneVerdicts.json")
    }

    func load() -> [MilestoneVerdictRecord] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([MilestoneVerdictRecord].self, from: data)) ?? []
    }

    func verdict(contractId: String, milestoneId: String) -> MilestoneVerdictRecord? {
        load().last { $0.contractId == contractId && $0.milestoneId == milestoneId }
    }

    func append(_ record: MilestoneVerdictRecord) {
        var all = load()
        all.append(record)
        if let data = try? JSONEncoder().encode(all) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

/// The verifier's entry: appointments recorded from signed contracts, plus a
/// code field for a contract handed over out-of-band. All local + existing
/// retrieval rails — nothing new on the server.
struct MilestoneVerdictsView: View {
    @ObservedObject var personaManager: PersonaManager

    @State private var appointments: [VerifierAppointment] = []
    @State private var codeInput = ""
    @State private var isFetching = false
    @State private var fetchError: String?

    var body: some View {
        List {
            if appointments.isEmpty {
                Section {
                    Text("When both parties appoint you and you sign the contract, it appears here. You can also open a contract by its access code.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            } else {
                Section("Your Appointments") {
                    ForEach(appointments.reversed()) { appointment in
                        NavigationLink {
                            ContractVerdictView(appointment: appointment, personaManager: personaManager)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(appointment.title)
                                    .font(.subheadline.weight(.medium))
                                Text("\(appointment.milestones.count) milestone\(appointment.milestones.count == 1 ? "" : "s")")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }

            Section {
                HStack(spacing: 8) {
                    Image(systemName: "number").foregroundColor(.secondary)
                    TextField("Contract code, e.g. 451-7892", text: $codeInput)
                        .autocorrectionDisabled(true)
                        .platformAutocapitalization(.never)
                        .onSubmit { Task { await fetchByCode() } }
                    if isFetching {
                        ProgressView().scaleEffect(0.8)
                    } else if !codeInput.trimmingCharacters(in: .whitespaces).isEmpty {
                        Button("Open") { Task { await fetchByCode() } }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.bordered)
                    }
                }
                if let fetchError {
                    Text(fetchError).font(.caption).foregroundColor(.red)
                }
            } header: {
                Text("Have a Contract Code?")
            }
        }
        .navigationTitle("Verdicts")
        .inlineNavigationTitle()
        .onAppear { appointments = VerifierAppointmentStore.shared.load() }
    }

    private func fetchByCode() async {
        guard let me = personaManager.activePersona() else { return }
        let code = codeInput.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !code.isEmpty else { return }
        await MainActor.run { isFetching = true; fetchError = nil }
        defer { Task { @MainActor in isFetching = false } }
        do {
            let doc = try await DocumentSigningService.fetchDocumentByAccessCode(code, signerDID: me.id)
            let meta = doc.metadata ?? [:]
            guard meta["requestType"] == "milestone-contract" else {
                await MainActor.run { fetchError = "That code isn't a milestone contract." }
                return
            }
            guard meta["verifierDID"] == me.id else {
                await MainActor.run { fetchError = "This contract names a different verifier." }
                return
            }
            let appointment = VerifierAppointment(
                id: doc.documentId,
                title: doc.displayTitle,
                milestonesJSON: meta["milestones"] ?? "[]",
                partyADID: meta["partyADID"] ?? "",
                partyBDID: meta["partyBDID"] ?? "",
                acceptedAt: ISO8601DateFormatter().string(from: Date()))
            VerifierAppointmentStore.shared.append(appointment)
            await MainActor.run {
                codeInput = ""
                appointments = VerifierAppointmentStore.shared.load()
            }
        } catch {
            await MainActor.run { fetchError = "Couldn't find a contract for \(code)." }
        }
    }
}

/// One contract's milestones with their verdict states; tap one to judge it.
struct ContractVerdictView: View {
    let appointment: VerifierAppointment
    @ObservedObject var personaManager: PersonaManager
    @State private var refresh = false

    var body: some View {
        List {
            Section {
                ForEach(appointment.milestones) { milestone in
                    let verdict = MilestoneVerdictStore.shared.verdict(
                        contractId: appointment.id, milestoneId: milestone.id)
                    NavigationLink {
                        VerdictSigningView(appointment: appointment,
                                           milestone: milestone,
                                           personaManager: personaManager,
                                           onIssued: { refresh.toggle() })
                    } label: {
                        HStack {
                            if let verdict {
                                Image(systemName: verdict.complete ? "checkmark.seal.fill" : "xmark.seal.fill")
                                    .foregroundColor(verdict.complete ? .green : .red)
                            } else {
                                Image(systemName: "circle.dashed")
                                    .foregroundColor(.secondary)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(milestone.title).font(.subheadline)
                                if !milestone.payout.isEmpty {
                                    Text(milestone.payout).font(.caption).foregroundColor(.secondary)
                                }
                            }
                            Spacer()
                            if let verdict {
                                Text(verdict.complete ? "Complete" : "Not complete")
                                    .font(.caption)
                                    .foregroundColor(verdict.complete ? .green : .red)
                            }
                        }
                    }
                }
            } header: {
                Text("Milestones")
            } footer: {
                Text("Each verdict — complete or not — is a signed document sent to both parties. A failed inspection is a signed fact too.")
            }
        }
        .id(refresh)
        .navigationTitle(appointment.title)
        .inlineNavigationTitle()
    }
}

/// Judging one milestone: verdict, measurement observed, note — then the
/// signature. The verdict document is addressed to both parties (it lands in
/// their feeds through the ordinary rails) and carries `respondsTo` so any
/// client can hang it off the contract.
struct VerdictSigningView: View {
    let appointment: VerifierAppointment
    let milestone: MilestoneSpec
    @ObservedObject var personaManager: PersonaManager
    var onIssued: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var complete = true
    @State private var measurement = ""
    @State private var note = ""
    @State private var isSigning = false
    @State private var errorMessage: String?
    @State private var issued = false

    var body: some View {
        Form {
            Section("Milestone") {
                Text(milestone.title).font(.subheadline.weight(.medium))
                if !milestone.detail.isEmpty {
                    Text(milestone.detail).font(.footnote).foregroundColor(.secondary)
                }
                if !milestone.measurement.isEmpty {
                    LabeledContent("Agreed measurement", value: milestone.measurement)
                        .font(.footnote)
                }
                if !milestone.payout.isEmpty {
                    LabeledContent("Payout on completion", value: milestone.payout)
                        .font(.footnote)
                }
            }

            if issued {
                Section {
                    Label(complete ? "Verdict issued: COMPLETE" : "Verdict issued: NOT COMPLETE",
                          systemImage: complete ? "checkmark.seal.fill" : "xmark.seal.fill")
                        .font(.headline)
                        .foregroundColor(complete ? .green : .red)
                    Text("Your signed verdict has been sent to both parties' feeds.")
                        .font(.footnote).foregroundColor(.secondary)
                    Button("Done") { dismiss() }
                }
            } else {
                Section("Your Verdict") {
                    Picker("Verdict", selection: $complete) {
                        Text("Complete").tag(true)
                        Text("Not complete").tag(false)
                    }
                    .pickerStyle(.segmented)
                    TextField("Measurement observed, e.g. 512 sq ft", text: $measurement)
                    TextField("Note (optional)", text: $note, axis: .vertical)
                        .lineLimit(2...4)
                }

                Section {
                    Button {
                        Task { await issue() }
                    } label: {
                        HStack {
                            if isSigning { ProgressView() }
                            Label(isSigning ? "Signing…" : "Sign Verdict", systemImage: "signature")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(isSigning)
                } footer: {
                    Text("Your signature makes this the authoritative record for this milestone, under the appointment both parties signed. It cannot be quietly amended — a change is a new signed verdict.")
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "xmark.circle.fill")
                            .font(.caption).foregroundColor(.red)
                    }
                }
            }
        }
        .navigationTitle("Milestone Verdict")
        .inlineNavigationTitle()
    }

    private func issue() async {
        guard let verifier = personaManager.activePersona() else { return }
        await MainActor.run { isSigning = true; errorMessage = nil }
        defer { Task { @MainActor in isSigning = false } }

        let timestamp = ISO8601DateFormatter().string(from: Date())
        let verdictWord = complete ? "COMPLETE" : "NOT COMPLETE"
        let trimmedMeasurement = measurement.trimmingCharacters(in: .whitespaces)
        let trimmedNote = note.trimmingCharacters(in: .whitespaces)

        let verdictText = """
        MILESTONE VERDICT — \(appointment.title)

        Milestone: \(milestone.title) (\(milestone.id))
        Verdict: \(verdictWord)
        Measurement observed: \(trimmedMeasurement.isEmpty ? "—" : trimmedMeasurement)
        Note: \(trimmedNote.isEmpty ? "—" : trimmedNote)
        Verifier: \(verifier.name) (\(verifier.handle))
        Date: \(timestamp)

        Issued under the verifier appointment both parties signed in contract
        \(appointment.id).
        """

        // The canonical message the verifier's key signs — verdict, milestone,
        // and contract all inside the signature.
        let canonical = "milestone-verdict|\(appointment.id)|\(milestone.id)|\(verdictWord)|\(trimmedMeasurement)|\(verifier.id)|\(timestamp)"

        do {
            let signature = try SecureEnclaveKeyStore.sign(Data(canonical.utf8), for: verifier.id)
            let signatureB64 = Data(signature.derRepresentation).base64EncodedString()

            var metadata = DocumentMetadata451(
                id: UUID().uuidString,
                title: "Verdict: \(milestone.title) — \(verdictWord)",
                description: "Milestone verdict for \(appointment.title)",
                type: "milestone-verdict",
                signers: [
                    .init(did: verifier.id, role: "notary", displayName: verifier.name),
                    .init(did: appointment.partyADID, role: "reviewer"),
                    .init(did: appointment.partyBDID, role: "reviewer"),
                ]
            )
            metadata.customFields = [
                "requestType": "milestone-verdict",
                "respondsTo": appointment.id,
                "milestoneId": milestone.id,
                "milestoneTitle": milestone.title,
                "verdict": verdictWord,
                "measurement": trimmedMeasurement,
                "verifierDID": verifier.id,
                "verifierName": verifier.name,
                "canonicalSignature": signatureB64,
                "verdictText": verdictText
            ]

            // Both contract parties, so the verdict lands in their To Sign feed — signing it is
            // acknowledgment of receipt, not agreement. The verdict's authority comes from the
            // appointment they already signed, not from these signatures.
            let body = try Server451DocumentEnvelope.make(
                content: verdictText,
                metadata: metadata,
                author: verifier,
                accessRights: .privateRights,
                participants: [appointment.partyADID, appointment.partyBDID]
            )
            let response = try await DocumentSigningService.uploadDocument(
                documentData: body,
                originalFilename: "milestone-verdict.json",
                metadata: nil,
                useEmbeddedMetadata: true
            )

            MilestoneVerdictStore.shared.append(MilestoneVerdictRecord(
                id: UUID().uuidString,
                contractId: appointment.id,
                milestoneId: milestone.id,
                milestoneTitle: milestone.title,
                complete: complete,
                measurement: trimmedMeasurement,
                note: trimmedNote,
                signedAt: timestamp,
                signatureBase64: signatureB64,
                verdictDocumentId: response.documentId
            ))
            onIssued()
            await MainActor.run {
                withAnimation { issued = true }
            }
        } catch {
            await MainActor.run {
                errorMessage = "Could not issue the verdict. \(error.localizedDescription)"
            }
        }
    }
}

#Preview("Milestone contract") {
    NavigationStack {
        MilestoneContractComposerView(personaManager: PersonaManager())
    }
}

#Preview("Consent signing") {
    NavigationStack {
        ConsentSignFlowView(code: "451-7892", personaManager: PersonaManager())
    }
}

#Preview {
    SignatorCreateDeckView(personaManager: PersonaManager())
}

#Preview("Persona gate") {
    PersonaGateView(personaManager: PersonaManager(),
                    action: SignatorActions.action(id: "signdoc"))
}
