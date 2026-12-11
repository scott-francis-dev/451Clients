//
//  SecureEnclaveKeyStore.swift
//  451Wallet
//
//  Secure Enclave-backed key storage for maximum security
//  Private keys NEVER leave the Secure Enclave hardware
//
//  Post-quantum: a persona holds TWO keypairs, not one.
//
//  The old design published a single P-256 key and used it for both signatures
//  and for receiving sealed documents — the same curve point reinterpreted for
//  ECDH. ML-DSA has no key-agreement operation at all, so that trick has no
//  post-quantum equivalent and the two purposes must be separate keys:
//
//      signing   ML-DSA-65   (FIPS 204)  — attestations, claims, consent
//      sealing   ML-KEM-768  (FIPS 203)  — receiving documents sealed to a persona
//
//  Both live in the Secure Enclave on hardware that has one, and both fall back
//  to software keys on the simulator and on devices without an Enclave.
//

import Foundation
import CryptoKit
import Security
import LocalAuthentication

/// Why a persona that required user-presence protection could not be given it.
/// Carried on the error so the refusal names the obstacle instead of asserting
/// that one existed.
public enum ProtectionFailure: String {
    /// The device has no Secure Enclave, so no key here can be hardware-gated.
    case secureEnclaveUnavailable
    /// The device has no passcode and no biometric enrolment, so there is
    /// nothing to check presence against. Note this is NOT "no Face ID":
    /// `.userPresence` is satisfied by the passcode too.
    case deviceAuthenticationUnavailable
    /// The platform rejected the `[.privateKeyUsage, .userPresence]` flags.
    case accessControlRejected
    /// The Enclave refused to create a key under those flags.
    case enclaveKeyCreationRefused

    var explanation: String {
        switch self {
        case .secureEnclaveUnavailable:
            return "this device has no Secure Enclave"
        case .deviceAuthenticationUnavailable:
            return "this device has no passcode or biometric enrolment set up"
        case .accessControlRejected:
            return "the system rejected the user-presence access control"
        case .enclaveKeyCreationRefused:
            return "the Secure Enclave refused to create a key requiring user presence"
        }
    }
}

/// Conforms to `LocalizedError`, not merely `Error`, and that is load-bearing.
/// A plain `localizedDescription` property is invisible through an `any Error`
/// existential — every `catch { show(error.localizedDescription) }` in the app
/// would render "The operation couldn't be completed. (error 2.)" and discard
/// every detail below.
enum SecureEnclaveKeyStoreError: Error, LocalizedError {
    case secureEnclaveNotAvailable
    case keyGenerationFailed
    case keyNotFound
    case biometricAuthenticationFailed
    case keychainError(OSStatus)
    case invalidKeyData
    /// A public persona required a gated signing key and could not have one.
    case protectionUnavailable(ProtectionFailure)

    var errorDescription: String? {
        switch self {
        case .secureEnclaveNotAvailable:
            return "Secure Enclave is not available on this device"
        case .keyGenerationFailed:
            return "Failed to generate key in Secure Enclave"
        case .keyNotFound:
            return "Private key not found"
        case .biometricAuthenticationFailed:
            return "Biometric authentication failed"
        case .keychainError(let status):
            return "Keychain error: \(status)"
        case .invalidKeyData:
            return "Invalid key data"
        case .protectionUnavailable(let reason):
            return "This persona's signing key must require your presence before it "
                + "can authorize anything, and \(reason.explanation). A key without "
                + "that protection would sign publications with no confirmation, so "
                + "it was not created."
        }
    }
}

/// What protection a persona's signing key actually ended up with.
///
/// Recorded, not inferred. `createKey` degrades rather than failing: with no
/// biometric enrolment, or when the access-control flags are rejected, it still
/// produces a usable key — just one with no user-presence check between a caller
/// and a signature. That downgrade previously left no trace but a console line,
/// so afterwards a persona created that way was indistinguishable from one
/// created correctly, and anything reporting "biometric protected" would have
/// been guessing.
public enum KeyProtection: String {
    /// Enclave-resident and gated on `[.privateKeyUsage, .userPresence]`.
    case userPresence
    /// Usable but ungated — no user-presence check stands between a caller and a
    /// signature. Either the Enclave was unavailable (simulator, older device) or
    /// biometric key creation failed.
    case none
}

/// The two public keys a persona publishes. A verifier needs `signing`; a sender
/// sealing a document to this persona needs `sealing`.
struct PersonaPublicKeys {
    let signing: MLDSA65.PublicKey
    let sealing: MLKEM768.PublicKey
    /// What the signing key is actually protected by — never what was requested.
    let protection: KeyProtection

    /// ML-DSA-65 public key bytes, base64 — the persona record's signing key.
    var signingBase64: String { signing.rawRepresentation.base64EncodedString() }

    /// ML-KEM-768 public key bytes, base64 — what a sender encapsulates to.
    var sealingBase64: String { sealing.rawRepresentation.base64EncodedString() }
}

struct SecureEnclaveKeyStore {

    // MARK: - Keychain Coordinates
    //
    // Everything is a generic-password item holding opaque bytes. ML-DSA and
    // ML-KEM have no `kSecAttrKeyType`, so the old `kSecClassKey` +
    // `kSecAttrKeyTypeECSECPrimeRandom` form cannot describe them.
    //
    // These service names are new on purpose. A persona created before the
    // post-quantum migration has P-256 material under the old names, which must
    // not be mistaken for a usable key — under these names it reads as "no key"
    // instead of as a key that fails at signing time.

    private enum Service {
        static let signingEnclave  = "451.persona.signing.mldsa65"
        static let signingSoftware = "451.persona.signing.mldsa65.software"
        static let sealingEnclave  = "451.persona.sealing.mlkem768"
        static let sealingSoftware = "451.persona.sealing.mlkem768.software"
        /// The recorded `KeyProtection` raw value for the signing key.
        static let signingProtection = "451.persona.signing.protection"

        /// Pre-migration P-256 coordinates, retained only so `deleteKey` can
        /// purge them. Nothing reads these.
        static let legacyEnclave = "SecureEnclaveKeyReference"
    }

    // MARK: - Key Generation

    /// Creates a persona's signing and sealing keypairs and returns both public
    /// keys. The private halves stay in the Secure Enclave where one exists.
    ///
    /// Both keypairs are created together: a persona with only one of them is
    /// either unable to sign or unable to receive, and neither is a state worth
    /// representing.
    static func createKey(for personaId: String, requireBiometrics: Bool = true) throws -> PersonaPublicKeys {
        print("🔐 [SecureEnclave] Creating keys for persona: \(personaId)")
        print("🔐 [SecureEnclave] Biometrics required: \(requireBiometrics)")

        #if targetEnvironment(simulator)
        // The one sanctioned exception. There is no Enclave to gate on, and nothing
        // published from a simulator is real — so creation proceeds ungated and says
        // so, rather than refusing and making the simulator useless for the flow.
        if requireBiometrics {
            print("⚠️ [SecureEnclave] Simulator: creating UNGATED keys for \(personaId). "
                + "Permitted here and nowhere else; recorded as protection: none.")
        }
        return try createSoftwareKeys(for: personaId)
        #else
        guard SecureEnclave.isAvailable else {
            // Refuse rather than hand back a key that cannot possibly be gated.
            if requireBiometrics {
                print("❌ [SecureEnclave] \(personaId) requires user-presence protection "
                    + "and this device has no Secure Enclave. Refusing.")
                throw SecureEnclaveKeyStoreError.protectionUnavailable(.secureEnclaveUnavailable)
            }
            print("⚠️ [SecureEnclave] Secure Enclave not available, falling back to software keys")
            return try createSoftwareKeys(for: personaId)
        }

        print("✅ [SecureEnclave] Secure Enclave is available")

        let signingKey: SecureEnclave.MLDSA65.PrivateKey
        let protection: KeyProtection

        if requireBiometrics {
            // Any failure from here throws, naming the obstacle. There is deliberately
            // no fallback: a key that cannot require presence must not be created and
            // then described as if it could.
            let accessControl = try userPresenceAccessControl()
            let authContext = LAContext()
            authContext.localizedReason = "Authenticate to create secure signing key"

            print("🔐 [SecureEnclave] Creating ML-DSA-65 key with biometric protection...")
            do {
                signingKey = try SecureEnclave.MLDSA65.PrivateKey(
                    accessControl: accessControl,
                    authenticationContext: authContext
                )
            } catch {
                print("❌ [SecureEnclave] Biometric key creation refused: \(error)")
                print("❌ [SecureEnclave] Error type: \(type(of: error))")
                if let nsError = error as NSError? {
                    print("❌ [SecureEnclave] Error domain: \(nsError.domain), code: \(nsError.code)")
                    print("❌ [SecureEnclave] Error userInfo: \(nsError.userInfo)")
                }
                throw SecureEnclaveKeyStoreError.protectionUnavailable(.enclaveKeyCreationRefused)
            }
            protection = .userPresence
            print("✅ [SecureEnclave] ML-DSA-65 key created with biometrics")
        } else {
            // No gating was asked for, so there is nothing to refuse — but the
            // result is still recorded as ungated rather than left to inference.
            print("🔐 [SecureEnclave] Creating ML-DSA-65 key without biometric protection...")
            signingKey = try SecureEnclave.MLDSA65.PrivateKey()
            protection = .none
        }

        // Sealing key. Deliberately not biometric-gated: unsealing happens while
        // rendering a document a persona already has access to, and a biometric
        // prompt per document body is not a usable flow.
        print("🔐 [SecureEnclave] Creating ML-KEM-768 sealing key...")
        let sealingKey = try SecureEnclave.MLKEM768.PrivateKey()
        print("✅ [SecureEnclave] ML-KEM-768 key created")

        try store(signingKey.dataRepresentation, service: Service.signingEnclave, account: personaId)
        try store(sealingKey.dataRepresentation, service: Service.sealingEnclave, account: personaId)
        try store(Data(protection.rawValue.utf8), service: Service.signingProtection, account: personaId)

        print("✅ [SecureEnclave] Keys created and stored for: \(personaId) (protection: \(protection.rawValue))")
        return PersonaPublicKeys(
            signing: signingKey.publicKey,
            sealing: sealingKey.publicKey,
            protection: protection
        )
        #endif
    }

    /// Access control requiring user presence, or a throw naming why it could
    /// not be built. It used to return nil for both obstacles and let the caller
    /// degrade; the two causes need telling apart because only one of them is
    /// something the person holding the device can fix.
    ///
    /// The policy checked here is `.deviceOwnerAuthentication`, deliberately NOT
    /// `.deviceOwnerAuthenticationWithBiometrics`. The flag requested below is
    /// `.userPresence`, which the system satisfies with biometry **or** the
    /// device passcode — so asking the stricter question refused persona
    /// creation on a passcode-only device whose key would have been properly
    /// gated. The pre-check and the requested flag have to ask the same question.
    private static func userPresenceAccessControl() throws -> SecAccessControl {
        print("🔐 [SecureEnclave] Setting up user-presence protection...")

        let context = LAContext()
        var policyError: NSError?
        let canEvaluate = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError)

        if let policyError {
            print("⚠️ [SecureEnclave] Device-authentication check error: \(policyError)")
        }
        print("🔐 [SecureEnclave] Device authentication available: \(canEvaluate)")

        guard canEvaluate else {
            print("❌ [SecureEnclave] No passcode or biometric enrolment on this device. Refusing.")
            throw SecureEnclaveKeyStoreError.protectionUnavailable(.deviceAuthenticationUnavailable)
        }

        // userPresence rather than biometryAny or biometryCurrentSet. biometryAny
        // would strand a persona whose owner turns Face ID off; biometryCurrentSet
        // destroys the key outright when enrolment changes, which for a signing
        // key means that persona can never sign again. It also produced -50 errors
        // here. userPresence keeps the gesture requirement while letting the
        // passcode stand in.
        var accessControlError: Unmanaged<CFError>?
        guard let accessControl = SecAccessControlCreateWithFlags(
            kCFAllocatorDefault,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            [.privateKeyUsage, .userPresence],
            &accessControlError
        ) else {
            if let cfError = accessControlError?.takeRetainedValue() {
                print("❌ [SecureEnclave] Failed to create access control: \(cfError)")
                print("❌ [SecureEnclave] Error domain: \(CFErrorGetDomain(cfError))")
                print("❌ [SecureEnclave] Error code: \(CFErrorGetCode(cfError))")
            }
            print("❌ [SecureEnclave] Refusing rather than creating an ungated key.")
            throw SecureEnclaveKeyStoreError.protectionUnavailable(.accessControlRejected)
        }

        print("✅ [SecureEnclave] Access control created successfully")
        return accessControl
    }

    /// Simulator and no-Enclave fallback. Seeds are stored, not expanded keys,
    /// because that is the representation CryptoKit round-trips.
    private static func createSoftwareKeys(for personaId: String) throws -> PersonaPublicKeys {
        let signingKey = try MLDSA65.PrivateKey()
        let sealingKey = try MLKEM768.PrivateKey()

        try store(signingKey.seedRepresentation, service: Service.signingSoftware, account: personaId)
        try store(sealingKey.seedRepresentation, service: Service.sealingSoftware, account: personaId)
        // Software keys cannot be gated on user presence: the private half is in
        // the keychain, not the Enclave, and nothing stands between a caller and it.
        try store(Data(KeyProtection.none.rawValue.utf8), service: Service.signingProtection, account: personaId)

        print("✅ [SecureEnclave] Stored software keys for: \(personaId) (protection: none)")
        return PersonaPublicKeys(
            signing: signingKey.publicKey,
            sealing: sealingKey.publicKey,
            protection: .none
        )
    }

    // MARK: - Keychain Primitives

    /// Writes opaque key bytes, replacing whatever was there.
    private static func store(_ data: Data, service: String, account: String) throws {
        print("🔐 [SecureEnclave] Storing \(data.count) bytes under \(service)")

        let identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service
        ]

        let deleteStatus = SecItemDelete(identity as CFDictionary)
        if deleteStatus != errSecSuccess && deleteStatus != errSecItemNotFound {
            print("⚠️ [SecureEnclave] Delete returned status: \(deleteStatus)")
        }

        var query = identity
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            print("❌ [SecureEnclave] Failed to add item, status: \(status)")
            print("❌ [SecureEnclave] Status description: \(SecCopyErrorMessageString(status, nil) as String? ?? "Unknown")")
            throw SecureEnclaveKeyStoreError.keychainError(status)
        }

        print("✅ [SecureEnclave] Stored \(service) for: \(account)")
    }

    /// Reads opaque key bytes, or nil when absent.
    private static func load(service: String, account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
            kSecReturnData as String: true
        ]

        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return data
    }

    private static func exists(service: String, account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
            kSecReturnData as String: false
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    private static func remove(service: String, account: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service
        ]
        return SecItemDelete(query as CFDictionary)
    }

    // MARK: - Key Retrieval

    /// Loads the persona's signing key, Secure Enclave first, software second.
    static func loadSigningKey(for personaId: String) throws -> any SigningKey {
        if let data = load(service: Service.signingEnclave, account: personaId) {
            do {
                let key = try SecureEnclave.MLDSA65.PrivateKey(dataRepresentation: data)
                print("✅ [SecureEnclave] Loaded Secure Enclave ML-DSA-65 key")
                return key
            } catch {
                print("❌ [SecureEnclave] Failed to load Enclave signing key: \(error)")
                throw SecureEnclaveKeyStoreError.invalidKeyData
            }
        }

        guard let seed = load(service: Service.signingSoftware, account: personaId) else {
            throw SecureEnclaveKeyStoreError.keyNotFound
        }

        print("⚠️ [SecureEnclave] Falling back to software ML-DSA-65 key")
        do {
            return try MLDSA65.PrivateKey(seedRepresentation: seed, publicKey: nil)
        } catch {
            print("❌ [SecureEnclave] Failed to load software signing key: \(error)")
            throw SecureEnclaveKeyStoreError.invalidKeyData
        }
    }

    /// Loads the persona's sealing key — the half that opens documents sealed to
    /// it. This is what `personaKeysCanDecrypt` used to have no answer for.
    static func loadSealingKey(for personaId: String) throws -> any SealingKey {
        if let data = load(service: Service.sealingEnclave, account: personaId) {
            do {
                let key = try SecureEnclave.MLKEM768.PrivateKey(dataRepresentation: data)
                print("✅ [SecureEnclave] Loaded Secure Enclave ML-KEM-768 key")
                return key
            } catch {
                print("❌ [SecureEnclave] Failed to load Enclave sealing key: \(error)")
                throw SecureEnclaveKeyStoreError.invalidKeyData
            }
        }

        guard let seed = load(service: Service.sealingSoftware, account: personaId) else {
            throw SecureEnclaveKeyStoreError.keyNotFound
        }

        print("⚠️ [SecureEnclave] Falling back to software ML-KEM-768 key")
        do {
            return try MLKEM768.PrivateKey(seedRepresentation: seed, publicKey: nil)
        } catch {
            print("❌ [SecureEnclave] Failed to load software sealing key: \(error)")
            throw SecureEnclaveKeyStoreError.invalidKeyData
        }
    }

    /// The persona's published public keys, recovered from stored private keys.
    static func publicKeys(for personaId: String) throws -> PersonaPublicKeys {
        PersonaPublicKeys(
            signing: try loadSigningKey(for: personaId).signingPublicKey,
            sealing: try loadSealingKey(for: personaId).sealingPublicKey,
            protection: keyProtection(for: personaId) ?? .none
        )
    }

    /// What the persona's signing key is actually protected by, or nil when the
    /// persona has no key here. Unrecorded reads as `.none` rather than as
    /// protected: a key whose protection nobody wrote down was not gated.
    static func keyProtection(for personaId: String) -> KeyProtection? {
        guard keyExists(for: personaId) else { return nil }
        guard let data = load(service: Service.signingProtection, account: personaId),
              let raw = String(data: data, encoding: .utf8),
              let protection = KeyProtection(rawValue: raw) else { return KeyProtection.none }
        return protection
    }

    // MARK: - Signing Operations

    /// Signs data with the persona's key and returns the signature bytes.
    ///
    /// ML-DSA signatures have no DER or raw variants — the 3,309 bytes are the
    /// signature. Signing happens inside the Secure Enclave when the key lives
    /// there; `loadSigningKey` logs which kind it found.
    static func sign(_ data: Data, for personaId: String) throws -> Data {
        let key = try loadSigningKey(for: personaId)
        return try key.signatureBytes(for: data)
    }

    // MARK: - Unsealing Operations

    /// Recovers the shared secret from an ML-KEM ciphertext sealed to this
    /// persona. Decapsulation happens inside the Enclave when the key lives there.
    static func decapsulate(_ encapsulated: Data, for personaId: String) throws -> SymmetricKey {
        let key = try loadSealingKey(for: personaId)
        return try key.sharedSecret(fromEncapsulated: encapsulated)
    }

    // MARK: - Key Deletion

    /// Deletes every key a persona holds, including pre-migration P-256 material.
    static func deleteKey(for personaId: String) {
        let statuses = [
            Service.signingEnclave,
            Service.signingSoftware,
            Service.sealingEnclave,
            Service.sealingSoftware,
            Service.signingProtection,
            Service.legacyEnclave
        ].map { remove(service: $0, account: personaId) }

        // The pre-migration software key was a kSecClassKey EC item, not a
        // generic password, so it needs its own query.
        let legacyTag = "org.the451project.secureenclave.\(personaId)".data(using: .utf8)!
        SecItemDelete([
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: legacyTag
        ] as CFDictionary)

        if statuses.contains(errSecSuccess) {
            print("✅ [SecureEnclave] Deleted keys for: \(personaId)")
        } else if statuses.allSatisfy({ $0 == errSecItemNotFound }) {
            print("⚠️ [SecureEnclave] Keys not found for deletion: \(personaId)")
        } else {
            print("❌ [SecureEnclave] Failed to delete some keys: \(statuses)")
        }
    }

    // MARK: - Helpers

    /// Whether a persona can sign. A persona created before the post-quantum
    /// migration reads as false here — its P-256 material is not a usable key.
    static func keyExists(for personaId: String) -> Bool {
        exists(service: Service.signingEnclave, account: personaId)
            || exists(service: Service.signingSoftware, account: personaId)
    }

    /// Whether a persona can open documents sealed to it.
    static func sealingKeyExists(for personaId: String) -> Bool {
        exists(service: Service.sealingEnclave, account: personaId)
            || exists(service: Service.sealingSoftware, account: personaId)
    }
}

// MARK: - Protocols for Unified Key Use

/// What a signature claims to be, so a verifier knows how to read the bytes.
/// The raw value is the on-wire identifier the signing payloads carry.
public enum SignatureAlgorithm: String {
    case mldsa65 = "ML-DSA-65"

    /// The DID-document verification-method type that publishes this
    /// algorithm's key. No registered VC type exists for ML-DSA yet, so this
    /// name is ours and the server must agree with it.
    public var verificationMethodType: String {
        switch self {
        case .mldsa65: return "MlDsa65VerificationKey2026"
        }
    }
}

/// One signing key, whatever algorithm backs it.
///
/// `signatureBytes` returns the signature in its algorithm's canonical wire
/// encoding, so a caller can ship the blob without knowing what produced it —
/// which is why Enclave and software keys are interchangeable at every call site.
///
/// Deliberately not named `signature(for:)`. CryptoKit already spells that on
/// the key types below, and an overload differing only in return type makes
/// those existing calls ambiguous.
public protocol SigningKey {
    var algorithm: SignatureAlgorithm { get }
    var signingPublicKey: MLDSA65.PublicKey { get }
    func signatureBytes(for data: Data) throws -> Data
}

/// One sealing key — the half that opens what was sealed to a persona.
public protocol SealingKey {
    var sealingPublicKey: MLKEM768.PublicKey { get }
    func sharedSecret(fromEncapsulated ciphertext: Data) throws -> SymmetricKey
}

extension SecureEnclave.MLDSA65.PrivateKey: SigningKey {
    public var algorithm: SignatureAlgorithm { .mldsa65 }
    public var signingPublicKey: MLDSA65.PublicKey { publicKey }

    public func signatureBytes(for data: Data) throws -> Data {
        try signature(for: data)
    }
}

extension MLDSA65.PrivateKey: SigningKey {
    public var algorithm: SignatureAlgorithm { .mldsa65 }
    public var signingPublicKey: MLDSA65.PublicKey { publicKey }

    public func signatureBytes(for data: Data) throws -> Data {
        try signature(for: data)
    }
}

extension SecureEnclave.MLKEM768.PrivateKey: SealingKey {
    public var sealingPublicKey: MLKEM768.PublicKey { publicKey }

    public func sharedSecret(fromEncapsulated ciphertext: Data) throws -> SymmetricKey {
        try decapsulate(ciphertext)
    }
}

extension MLKEM768.PrivateKey: SealingKey {
    public var sealingPublicKey: MLKEM768.PublicKey { publicKey }

    public func sharedSecret(fromEncapsulated ciphertext: Data) throws -> SymmetricKey {
        try decapsulate(ciphertext)
    }
}
