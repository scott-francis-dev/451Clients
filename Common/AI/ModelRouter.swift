//
//  ModelRouter.swift
//  Common
//
//  Which language model runs which writing task.
//
//  The user's models are `ModelConfig`s (a name, a provider, its model name and address) kept in
//  user defaults; their API keys are in the Keychain, never in defaults or the configuration.
//  Each `WritingTask` may be assigned one of them. The rule:
//
//    - unassigned, a task runs on the on-device model (Apple's);
//    - assigned, it runs on that model and only that one: a failure is reported, not retried on
//      another provider — the author chose where their draft goes;
//    - a configuration that was deleted falls back to the on-device model, which sends nothing.
//
//  Choosing models and entering keys is a settings screen still to be agreed; this is the part
//  without a screen.
//

import Foundation
import Security

public struct ModelConfig: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var provider: ModelInfo.Provider
    /// The provider's model name; nil for Apple's.
    public var model: String?
    /// For OpenAI-compatible servers (required) and Anthropic (optional, default api.anthropic.com).
    public var baseURL: String?
    /// Claude's `output_config.effort`; nil for the model's default.
    public var effort: String?

    public init(id: String = UUID().uuidString, name: String, provider: ModelInfo.Provider, model: String? = nil,
                baseURL: String? = nil, effort: String? = nil) {
        self.id = id
        self.name = name
        self.provider = provider
        self.model = model
        self.baseURL = baseURL
        self.effort = effort
    }

    /// Ollama on this Mac, the usual local server.
    public static func ollama(model: String) -> ModelConfig {
        ModelConfig(name: "Ollama · \(model)", provider: .openAICompatible, model: model,
                    baseURL: "http://localhost:11434/v1")
    }

    public static func claude(model: String = AnthropicModel.defaultModel) -> ModelConfig {
        ModelConfig(name: "Claude · \(model)", provider: .anthropic, model: model, effort: "medium")
    }
}

/// Where API keys live. The Keychain in the apps; a dictionary in tests.
public protocol ModelKeyStore: Sendable {
    func key(for id: String) -> String?
    func setKey(_ key: String?, for id: String) throws
}

public struct KeychainModelKeys: ModelKeyStore {
    public static let service = "info.451.language-model-keys"
    public init() {}

    func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Self.service,
         kSecAttrAccount as String: id]
    }

    public func key(for id: String) -> String? {
        var q = query(id)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func setKey(_ key: String?, for id: String) throws {
        SecItemDelete(query(id) as CFDictionary)
        guard let key, !key.isEmpty else { return }
        var q = query(id)
        q[kSecValueData as String] = Data(key.utf8)
        // On this device only: not in iCloud Keychain, not in backups restored elsewhere.
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw LanguageModelFailure.unavailable("the Keychain refused the key (\(status))")
        }
    }
}

public final class ModelRouter: @unchecked Sendable {
    public static let shared = ModelRouter()

    static let configsKey = "LanguageModels.configs"
    static func assignmentKey(_ task: WritingTask) -> String { "LanguageModels.task.\(task.rawValue)" }

    let defaults: UserDefaults
    public let keys: any ModelKeyStore
    let onDevice: (any LanguageModel)?
    let session: URLSession
    private let lock = NSLock()

    /// - Parameter onDevice: the model unassigned tasks run on; Apple's where the OS has it.
    public init(defaults: UserDefaults = .standard, keys: any ModelKeyStore = KeychainModelKeys(),
                onDevice: (any LanguageModel)? = ModelRouter.appleModel(), session: URLSession = .shared) {
        self.defaults = defaults
        self.keys = keys
        self.onDevice = onDevice
        self.session = session
    }

    public static func appleModel() -> (any LanguageModel)? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) { return AppleFoundationModel() }
        #endif
        return nil
    }

    // MARK: - Configurations

    public var configs: [ModelConfig] {
        get {
            lock.lock(); defer { lock.unlock() }
            guard let data = defaults.data(forKey: Self.configsKey) else { return [] }
            return (try? JSONDecoder().decode([ModelConfig].self, from: data)) ?? []
        }
        set {
            lock.lock(); defer { lock.unlock() }
            defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.configsKey)
        }
    }

    /// Adds or replaces a configuration, and its key when one is given.
    public func save(_ config: ModelConfig, key: String? = nil) throws {
        if config.provider == .openAICompatible {
            guard let raw = config.baseURL, let url = URL(string: raw), ["http", "https"].contains(url.scheme ?? ""),
                  url.host != nil else {
                throw LanguageModelFailure.unavailable("\(config.name) needs an http(s) base URL")
            }
        }
        if let key { try keys.setKey(key, for: config.id) }
        var all = configs.filter { $0.id != config.id }
        all.append(config)
        configs = all
    }

    /// Removes a configuration, its key, and any assignment to it.
    public func remove(_ id: String) throws {
        configs = configs.filter { $0.id != id }
        try keys.setKey(nil, for: id)
        for task in WritingTask.allCases where assignment(for: task) == id { assign(task, to: nil) }
    }

    // MARK: - Assignments

    /// The configuration id a task runs on; nil is the on-device model.
    public func assignment(for task: WritingTask) -> String? {
        defaults.string(forKey: Self.assignmentKey(task))
    }

    /// Assign a task to a configuration, or back to the on-device model with nil.
    public func assign(_ task: WritingTask, to id: String?) {
        if let id { defaults.set(id, forKey: Self.assignmentKey(task)) } else {
            defaults.removeObject(forKey: Self.assignmentKey(task))
        }
    }

    // MARK: - Resolution

    public func model(for task: WritingTask) throws -> any LanguageModel {
        if let id = assignment(for: task), let config = configs.first(where: { $0.id == id }) {
            return try model(for: config)
        }
        guard let onDevice else {
            throw LanguageModelFailure.unavailable("no on-device model on this OS, and none assigned to \(task.rawValue)")
        }
        return onDevice
    }

    public func model(for config: ModelConfig) throws -> any LanguageModel {
        let keys = self.keys, id = config.id
        switch config.provider {
        case .apple:
            guard let onDevice else { throw LanguageModelFailure.unavailable("Apple's model isn't on this OS") }
            return onDevice
        case .anthropic:
            let base = config.baseURL.flatMap(URL.init(string:)) ?? URL(string: "https://api.anthropic.com")!
            return AnthropicModel(id: id, name: config.name, model: config.model ?? AnthropicModel.defaultModel,
                                  base: base, effort: config.effort, session: session, key: { keys.key(for: id) })
        case .openAICompatible:
            guard let raw = config.baseURL, let base = URL(string: raw) else {
                throw LanguageModelFailure.unavailable("\(config.name) has no base URL")
            }
            guard let model = config.model, !model.isEmpty else {
                throw LanguageModelFailure.unavailable("\(config.name) names no model")
            }
            return OpenAICompatibleModel(id: id, name: config.name, model: model, base: base, session: session,
                                         key: { keys.key(for: id) })
        }
    }

    /// Every task and where its text goes, for a settings screen to show.
    public func routes() -> [(task: WritingTask, model: ModelInfo?)] {
        WritingTask.allCases.map { task in (task, try? model(for: task).info) }
    }
}
