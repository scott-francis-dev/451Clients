// DomainDelegationView.swift
// Signator
//
// Grants another persona the right to publish under a domain this persona owns.
//
// This is the mechanism behind departmental delegation. A university's central IT
// proves `psu.edu`; a department proves its own subdomain `chem.psu.edu` through the
// ordinary claim flow (DomainClaimView — subdomains are just domains to the server);
// the department then grants each of its members publishing rights here.
//
// Delegation is deliberately ONE level deep: the server accepts a delegation as
// authorization to publish, but not as authorization to re-delegate. A grantee cannot
// pass the domain on. Departments therefore own their own subdomain rather than
// receiving a grant from the top.
//
// What the grant asserts is carried in `label`, which is inside the signed message —
// so "enrolled-grad-2026" is as tamper-evident as the grant itself. It says the owner
// vouches that this persona belongs to the domain, not that it endorses what they publish.

import SwiftUI
import CryptoKit

// MARK: - Wire Types

/// Mirrors the server's `DomainDelegateRequest`.
private struct DomainDelegateRequest: Encodable {
    let ownerDID: String
    let domain: String
    let granteeDID: String
    let label: String?
    let issuedAt: String
    let expiresAt: String?
    let ownerSignature: String
    // Storage scope — present only when the grant is also a write-capability
    // for the owner's datastore (signed via the V3 message format).
    let storageEndpoint: String?
    let storagePrefix: String?
    let storageQuotaMB: Int?
}

private struct DomainDelegateResponse: Decodable {
    let status: String
    let domain: String
    let granteeDID: String
    let blockRef: String
}

private struct ServerError: Decodable {
    let reason: String
}

// MARK: - View

struct DomainDelegationView: View {
    /// The persona issuing the grant. Must already have proven the domain.
    let owner: Persona
    /// Needed by PersonaResolver to look a grantee up by handle.
    @ObservedObject var personaManager: PersonaManager
    /// Prefills, used when this form opens from a publishing-access request
    /// in the To Sign feed.
    var initialGranteeInput: String = ""
    var initialLabel: String = ""
    /// The grantee's email local part, when known — the person-part of the
    /// derived publishing label (localpart.granteddomain).
    var initialPersonPart: String = ""

    @Environment(\.dismiss) private var dismiss

    @State private var provenDomains: [String] = []
    @State private var loadingDomains = true
    @State private var selectedDomain: String = ""

    @State private var granteeInput: String = ""
    @State private var resolvedGrantee: PersonaResolvedProfile?
    @State private var resolving = false

    @State private var label: String = ""
    @State private var setsExpiry: Bool = true
    @State private var expiryDate: Date = Date().addingTimeInterval(60 * 60 * 24 * 180)

    @State private var grantsStorage = false
    @State private var storageEndpoint = ""
    @State private var storagePrefix = ""
    @State private var storageQuotaMB = 512

    @State private var issuing = false
    @State private var issued: DomainDelegateResponse?
    @State private var errorMessage: String?

    /// A short controlled vocabulary. Free text is allowed, but grants only mean
    /// something to a reader if issuers broadly agree on the words.
    private let suggestedLabels = ["enrolled", "faculty", "staff", "affiliate"]

    private var granteeDID: String? {
        if let resolvedGrantee { return resolvedGrantee.did }
        let trimmed = granteeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("did:") ? trimmed : nil
    }

    private var storageEndpointLooksValid: Bool {
        let trimmed = storageEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("https://") && trimmed.count > 8
    }

    private var canIssue: Bool {
        !selectedDomain.isEmpty && granteeDID != nil && granteeDID != owner.id && !issuing
            && (!grantsStorage || storageEndpointLooksValid)
    }

    var body: some View {
        Form {
            if let issued {
                issuedSection(issued)
            } else {
                domainSection
                granteeSection
                resultingLabelSection
                labelSection
                storageSection
                expirySection
                issueSection
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }
        }
        .navigationTitle("Delegate Domain")
        .inlineNavigationTitle()
        .task {
            if granteeInput.isEmpty && !initialGranteeInput.isEmpty {
                granteeInput = initialGranteeInput
                await resolveGrantee()
            }
            if label.isEmpty { label = initialLabel }
            await loadProvenDomains()
        }
    }

    // MARK: - Sections

    private var domainSection: some View {
        Section {
            if loadingDomains {
                HStack { ProgressView(); Text("Checking proven domains…").foregroundColor(.secondary) }
            } else if provenDomains.isEmpty {
                Label("This persona has not proven any domain yet.", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundColor(.orange)
                Text("Prove one first under Verify a Domain — including a subdomain like chem.example.edu, which is what a department would own.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            } else {
                Picker("Domain", selection: $selectedDomain) {
                    ForEach(provenDomains, id: \.self) { Text($0).tag($0) }
                }
            }
        } header: {
            Text("Grant Under")
        } footer: {
            Text("Only domains this persona has proven can be delegated.")
                .font(.footnote)
        }
    }

    private var granteeSection: some View {
        Section {
            TextField("DID or handle", text: $granteeInput)
                .autocorrectionDisabled()
                .platformAutocapitalization(.never)
                .onChange(of: granteeInput) { _, _ in resolvedGrantee = nil }

            if resolving {
                HStack { ProgressView(); Text("Resolving…").foregroundColor(.secondary) }
            } else if let resolvedGrantee {
                VStack(alignment: .leading, spacing: 2) {
                    Label(resolvedGrantee.displayName, systemImage: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text(resolvedGrantee.did)
                        .font(.caption2).foregroundColor(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            } else if !granteeInput.isEmpty && granteeDID == nil {
                Button("Look Up") { Task { await resolveGrantee() } }
            }

            if granteeDID == owner.id {
                Label("A persona cannot delegate to itself.", systemImage: "xmark.circle")
                    .font(.footnote).foregroundColor(.red)
            }
        } header: {
            Text("Grant To")
        } footer: {
            Text("The grantee must already exist. A granted persona may publish under the domain, but cannot pass the grant on.")
                .font(.footnote)
        }
    }

    /// The publishing label this grant produces: the grantee's email local
    /// part under the granted domain. Derived on both ends, chosen by no one —
    /// the house decides only which domain it grants under.
    @ViewBuilder
    private var resultingLabelSection: some View {
        if !initialPersonPart.isEmpty {
            Section {
                Text(selectedDomain.isEmpty
                     ? "\(initialPersonPart).⟨domain⟩"
                     : "\(initialPersonPart).\(selectedDomain)")
                    .font(.system(.subheadline, design: .monospaced))
            } header: {
                Text("Resulting Publishing Label")
            } footer: {
                Text("Person-part from the grantee's email, domain from this grant. Neither side picks a name.")
                    .font(.footnote)
            }
        }
    }

    private var labelSection: some View {
        Section {
            TextField("e.g. enrolled-grad-2026", text: $label)
                .autocorrectionDisabled()
                .platformAutocapitalization(.never)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(suggestedLabels, id: \.self) { suggestion in
                        Button(suggestion) { label = suggestion }
                            .font(.caption)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(Color.indigo.opacity(0.12))
                            .foregroundColor(.indigo)
                            .clipShape(Capsule())
                            .buttonStyle(.plain)
                    }
                }
            }
        } header: {
            Text("What This Grant Says")
        } footer: {
            Text("Signed along with the grant, so it cannot be altered afterwards. Leave blank for an unrestricted grant.")
                .font(.footnote)
        }
    }

    private var storageSection: some View {
        Section {
            Toggle("Grant datastore access", isOn: $grantsStorage)
            if grantsStorage {
                TextField("Endpoint, e.g. https://store.example.edu", text: $storageEndpoint)
                    .autocorrectionDisabled()
                    .platformAutocapitalization(.never)
                    .platformKeyboardType(.url)
                TextField("Prefix (optional), e.g. /grad/nina", text: $storagePrefix)
                    .autocorrectionDisabled()
                    .platformAutocapitalization(.never)
                Stepper("Quota: \(storageQuotaMB) MB", value: $storageQuotaMB, in: 64...16384, step: 64)
                if !storageEndpoint.isEmpty && !storageEndpointLooksValid {
                    Label("Endpoint must be an https:// URL.", systemImage: "xmark.circle")
                        .font(.footnote).foregroundColor(.red)
                }
            }
        } header: {
            Text("Storage")
        } footer: {
            Text(grantsStorage
                 ? "Signed into the grant: the grantee may write to this endpoint, under this prefix, up to the quota — until the grant expires or is revoked. Storage-bearing grants use the V3 format, which the server must verify."
                 : "Without storage, this grant is namespace only — the grantee publishes under the domain from their own datastore.")
                .font(.footnote)
        }
    }

    private var expirySection: some View {
        Section {
            Toggle("Expires", isOn: $setsExpiry)
            if setsExpiry {
                DatePicker("Expiry", selection: $expiryDate, in: Date()..., displayedComponents: .date)
            }
        } header: {
            Text("Term")
        } footer: {
            Text(setsExpiry
                 ? "The grant lapses on its own. Issuing per term avoids ever having to revoke a departure."
                 : "A grant with no expiry stays valid until the block is superseded.")
                .font(.footnote)
        }
    }

    private var issueSection: some View {
        Section {
            Button {
                Task { await issueDelegation() }
            } label: {
                HStack {
                    if issuing { ProgressView() }
                    Text(issuing ? "Signing and issuing…" : "Issue Grant")
                        .fontWeight(.semibold)
                }
            }
            .disabled(!canIssue)
        }
    }

    private func issuedSection(_ result: DomainDelegateResponse) -> some View {
        Section {
            Label("Grant issued", systemImage: "checkmark.seal.fill")
                .font(.headline).foregroundColor(.green)
            VStack(alignment: .leading, spacing: 4) {
                Text("\(result.granteeDID) may now publish under \(result.domain).")
                    .font(.caption)
                Text("Block \(result.blockRef)")
                    .font(.caption2).foregroundColor(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Button("Issue Another") {
                issued = nil
                granteeInput = ""
                resolvedGrantee = nil
            }
            Button("Done") { dismiss() }
        }
    }

    // MARK: - Data

    /// Proven domains come from two on-chain places, matching what the server accepts
    /// as ownership: the creation block's `validatedDomains`, and any later
    /// `domainOwnershipAttestation` blocks. Both are filed under this persona's DID.
    private func loadProvenDomains() async {
        defer { Task { @MainActor in loadingDomains = false } }

        guard let encoded = owner.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: ServerConfig.baseURL + "/api/blocks?signator=" + encoded) else { return }

        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let blocks = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }

            var found: [String] = []
            for block in blocks {
                guard let payload = block["data"] as? [String: Any] else { continue }
                let type = payload["type"] as? String
                let body = payload["payload"] as? [String: Any]

                if type == "persona", let domains = body?["validatedDomains"] as? [String] {
                    found.append(contentsOf: domains)
                }
                if type == "domainOwnershipAttestation",
                   let domain = body?["domain"] as? String,
                   (body?["personaDID"] as? String) == owner.id {
                    found.append(domain)
                }
            }

            var seen = Set<String>()
            let unique = found.filter { seen.insert($0).inserted }
            await MainActor.run {
                provenDomains = unique
                if selectedDomain.isEmpty { selectedDomain = unique.first ?? "" }
            }
        } catch {
            await MainActor.run {
                errorMessage = "Could not load this persona's proven domains."
            }
        }
    }

    private func resolveGrantee() async {
        let input = granteeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        await MainActor.run { resolving = true; errorMessage = nil }
        defer { Task { @MainActor in resolving = false } }

        let resolver = PersonaResolver(baseURLString: ServerConfig.baseURL, personaManager: personaManager)
        do {
            let profile = try await resolver.resolveString(input)
            await MainActor.run { resolvedGrantee = profile }
        } catch {
            await MainActor.run { errorMessage = "No persona found for \"\(input)\"." }
        }
    }

    private func issueDelegation() async {
        guard let granteeDID else { return }
        await MainActor.run { issuing = true; errorMessage = nil }
        defer { Task { @MainActor in issuing = false } }

        let iso = ISO8601DateFormatter()
        let issuedAt = iso.string(from: Date())
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveLabel: String? = trimmedLabel.isEmpty ? nil : trimmedLabel
        let expiresAt: String? = setsExpiry ? iso.string(from: expiryDate) : nil

        let trimmedEndpoint = storageEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrefix = storagePrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let wantsStorage = grantsStorage && !trimmedEndpoint.isEmpty

        // Must match the server's DomainDelegationData.canonicalInput exactly.
        // Omitted values sign as literals: no label is "ANY", no expiry is "NEVER".
        // The expiry is inside the signature so a grant's term cannot be altered in flight.
        // V2 is the label-only grant and keeps verifying against today's server;
        // a storage-bearing grant signs the V3 form, which appends
        // endpoint:prefix:quota — inside the signature, so the capability's
        // scope cannot be altered in flight either.
        let message: String
        if wantsStorage {
            message = "451-DOMAIN-DELEGATION-V3:\(selectedDomain):\(granteeDID):\(effectiveLabel ?? "ANY"):\(issuedAt):\(expiresAt ?? "NEVER"):\(trimmedEndpoint):\(trimmedPrefix.isEmpty ? "ANY" : trimmedPrefix):\(storageQuotaMB)"
        } else {
            message = "451-DOMAIN-DELEGATION-V2:\(selectedDomain):\(granteeDID):\(effectiveLabel ?? "ANY"):\(issuedAt):\(expiresAt ?? "NEVER")"
        }

        do {
            let signature = try SecureEnclaveKeyStore.sign(Data(message.utf8), for: owner.id)
            let body = DomainDelegateRequest(
                ownerDID: owner.id,
                domain: selectedDomain,
                granteeDID: granteeDID,
                label: effectiveLabel,
                issuedAt: issuedAt,
                expiresAt: expiresAt,
                ownerSignature: signature.derRepresentation.base64EncodedString(),
                storageEndpoint: wantsStorage ? trimmedEndpoint : nil,
                storagePrefix: wantsStorage && !trimmedPrefix.isEmpty ? trimmedPrefix : nil,
                storageQuotaMB: wantsStorage ? storageQuotaMB : nil
            )

            guard let url = URL(string: ServerConfig.baseURL + "/api/persona/domain/delegate") else {
                throw URLError(.badURL)
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard (200...299).contains(http.statusCode) else {
                let reason = (try? JSONDecoder().decode(ServerError.self, from: data))?.reason
                await MainActor.run { errorMessage = reason ?? "Grant failed (\(http.statusCode))." }
                return
            }

            let result = try JSONDecoder().decode(DomainDelegateResponse.self, from: data)
            await MainActor.run { issued = result }
        } catch let urlError as URLError {
            _ = urlError
            await MainActor.run { errorMessage = "Could not reach the server." }
        } catch {
            await MainActor.run {
                errorMessage = "Could not sign the grant with this persona's key. \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Publishing access request (grantee-initiated)

/// The other direction: the member asks, and the request lands in the domain
/// owner's To Sign feed. Built on the ordinary document rails — the request is
/// a small JSON document whose required signer is the owner persona, so no new
/// server machinery is involved. The owner reviews it like any signing request;
/// SignDocumentView recognizes the type and opens the delegation form prefilled.
struct PublishingAccessRequestView: View {
    @ObservedObject var personaManager: PersonaManager
    /// The persona asking for access.
    let requester: Persona

    @Environment(\.dismiss) private var dismiss

    @State private var ownerInput = ""
    @State private var resolvedOwner: PersonaResolvedProfile?
    @State private var resolving = false
    @State private var requestedLabel = "enrolled"
    @State private var wantsStorage = false
    @State private var note = ""
    @State private var submitting = false
    @State private var submitted = false
    @State private var errorMessage: String?

    private let suggestedLabels = ["enrolled", "faculty", "staff", "affiliate"]

    private var ownerDID: String? {
        if let resolvedOwner { return resolvedOwner.did }
        let trimmed = ownerInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("did:") ? trimmed : nil
    }

    /// The requester's email local part — the person-part of any label a house
    /// grants. Derived, never chosen: "Sara.Lingley+x@woford.edu" → "sara.lingley".
    private var personPart: String? {
        guard let email = requester.email, let at = email.firstIndex(of: "@") else { return nil }
        var local = String(email[..<at])
        if let plus = local.firstIndex(of: "+") { local = String(local[..<plus]) }
        let parts = local.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        return parts.isEmpty ? nil : parts.joined(separator: ".")
    }

    /// What her label becomes if the owner grants: personPart.grantedDomain.
    private var derivedLabelPreview: String? {
        guard let personPart else { return nil }
        let domain = (resolvedOwner?.handle ?? ownerInput)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !domain.isEmpty else { return nil }
        return "\(personPart).\(domain)"
    }

    var body: some View {
        Form {
            if submitted {
                Section {
                    Label("Request sent", systemImage: "paperplane.fill")
                        .font(.headline).foregroundColor(.green)
                    Text("It will appear in the domain owner's To Sign feed. Their signature is the grant — you'll see it as a delegation once they issue it.")
                        .font(.footnote).foregroundColor(.secondary)
                    Button("Done") { dismiss() }
                }
            } else {
                ownerSection
                derivedLabelSection
                labelChoiceSection
                storageAskSection
                noteSection
                submitSection
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "xmark.circle.fill")
                        .font(.caption).foregroundColor(.red)
                }
            }
        }
        .navigationTitle("Request Access")
        .inlineNavigationTitle()
    }

    private var ownerSection: some View {
        Section {
            TextField("e.g. sociology.woford.edu", text: $ownerInput)
                .autocorrectionDisabled()
                .platformAutocapitalization(.never)
                .onChange(of: ownerInput) { _, _ in resolvedOwner = nil }

            if resolving {
                HStack { ProgressView(); Text("Resolving…").foregroundColor(.secondary) }
            } else if let resolvedOwner {
                VStack(alignment: .leading, spacing: 2) {
                    Label(resolvedOwner.displayName, systemImage: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text(resolvedOwner.did)
                        .font(.caption2).foregroundColor(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            } else if !ownerInput.isEmpty && ownerDID == nil {
                Button("Look Up") { Task { await resolveOwner() } }
            }
        } header: {
            Text("Domain Persona")
        } footer: {
            Text("The persona that proved the domain — a department's own persona, like sociology.woford.edu. Your request goes to whoever holds its key.")
                .font(.footnote)
        }
    }

    /// The publishing label is derived, never chosen: the house decides the
    /// domain; the person-part comes from the requester's email.
    @ViewBuilder
    private var derivedLabelSection: some View {
        if let preview = derivedLabelPreview {
            Section {
                Text(preview)
                    .font(.system(.subheadline, design: .monospaced))
                    .textSelection(.enabled)
            } header: {
                Text("Your Label, If Granted")
            } footer: {
                Text("Derived from your email\(requester.emailVerified ? " (verified)" : "") under the house's domain. You don't pick it — no one does.")
                    .font(.footnote)
            }
        } else if requester.email == nil || requester.email?.isEmpty == true {
            Section {
                Label("This persona has no email; the house will assign your name-part when granting.", systemImage: "info.circle")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
    }

    private var labelChoiceSection: some View {
        Section {
            TextField("e.g. enrolled-grad-2026", text: $requestedLabel)
                .autocorrectionDisabled()
                .platformAutocapitalization(.never)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(suggestedLabels, id: \.self) { suggestion in
                        Button(suggestion) { requestedLabel = suggestion }
                            .font(.caption)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(Color.indigo.opacity(0.12))
                            .foregroundColor(.indigo)
                            .clipShape(Capsule())
                            .buttonStyle(.plain)
                    }
                }
            }
        } header: {
            Text("Requested Standing")
        } footer: {
            Text("What you're asking the owner to vouch — your capacity at the domain, not your name.")
                .font(.footnote)
        }
    }

    private var storageAskSection: some View {
        Section {
            Toggle("Also request datastore access", isOn: $wantsStorage)
        } footer: {
            Text(wantsStorage
                 ? "Asks for write access to the domain's datastore. The owner sets endpoint, prefix, and quota when granting."
                 : "Without storage you publish under the domain from your own datastore.")
                .font(.footnote)
        }
    }

    private var noteSection: some View {
        Section("Message (optional)") {
            TextField("Anything that helps them recognize you", text: $note, axis: .vertical)
                .lineLimit(2...4)
        }
    }

    private var submitSection: some View {
        Section {
            Button {
                Task { await submit() }
            } label: {
                HStack {
                    if submitting { ProgressView() }
                    Text(submitting ? "Sending…" : "Send Request")
                        .fontWeight(.semibold)
                }
            }
            .disabled(ownerDID == nil || submitting)
        } footer: {
            if let email = requester.email, !email.isEmpty {
                Text("Your request carries your persona and \(email)\(requester.emailVerified ? " (verified)" : "") as evidence for the owner.")
                    .font(.footnote)
            }
        }
    }

    private func resolveOwner() async {
        let input = ownerInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        await MainActor.run { resolving = true; errorMessage = nil }
        defer { Task { @MainActor in resolving = false } }

        let resolver = PersonaResolver(baseURLString: ServerConfig.baseURL, personaManager: personaManager)
        do {
            let profile = try await resolver.resolveString(input)
            await MainActor.run { resolvedOwner = profile }
        } catch {
            await MainActor.run { errorMessage = "No persona found for \"\(input)\"." }
        }
    }

    private func submit() async {
        guard let ownerDID else { return }
        await MainActor.run { submitting = true; errorMessage = nil }
        defer { Task { @MainActor in submitting = false } }

        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload: [String: String] = [
            "type": "publishing-access-request",
            "requesterDID": requester.id,
            "requesterName": requester.name,
            "requesterHandle": requester.handle,
            "requesterEmail": requester.email ?? "",
            "requesterEmailVerified": requester.emailVerified ? "true" : "false",
            "domainOwnerDID": ownerDID,
            "personPart": personPart ?? "",
            "requestedLabel": requestedLabel.trimmingCharacters(in: .whitespacesAndNewlines),
            "requestsStorage": wantsStorage ? "true" : "false",
            "note": trimmedNote,
            "requestedAt": ISO8601DateFormatter().string(from: Date())
        ]

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let documentData = try encoder.encode(payload)

            var metadata = DocumentMetadata451(
                title: "Publishing access request: \(requester.name) → \(resolvedOwner?.displayName ?? ownerInput)",
                description: trimmedNote.isEmpty ? nil : trimmedNote,
                type: "publishing-access-request",
                signers: [
                    .init(did: ownerDID,
                          role: "contractParty",
                          displayName: resolvedOwner?.displayName)
                ]
            )
            // Flattened into PendingDocument.metadata, which is what lets the
            // owner's SignDocumentView recognize the request and prefill the
            // grant form.
            metadata.customFields = [
                "requestType": "publishing-access",
                "requesterDID": requester.id,
                "requestedLabel": requestedLabel.trimmingCharacters(in: .whitespacesAndNewlines),
                "requestsStorage": wantsStorage ? "true" : "false",
                // The person-part of the derived label, so the grant form can
                // preview localpart.granteddomain. Empty when the house must
                // assign it (no email on the persona).
                "personPart": personPart ?? ""
            ]

            // This one was already JSON, but sent multipart — so the server, which reads the
            // whole body as the document, never saw the metadata part at all. The envelope
            // carries the same payload as the document body with the declarations inside it.
            //
            // The domain owner is a participant: their signature is the grant.
            let requestJSON = String(data: documentData, encoding: .utf8) ?? "{}"
            let body = try Server451DocumentEnvelope.make(
                content: requestJSON,
                metadata: metadata,
                author: requester,
                accessRights: .privateRights,
                participants: [ownerDID]
            )
            _ = try await DocumentSigningService.uploadDocument(
                documentData: body,
                originalFilename: "publishing-access-request.json",
                metadata: nil,
                useEmbeddedMetadata: true
            )
            await MainActor.run { submitted = true }
        } catch {
            await MainActor.run {
                errorMessage = "Could not send the request. \(error.localizedDescription)"
            }
        }
    }
}
