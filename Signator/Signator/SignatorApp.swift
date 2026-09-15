//
//  SignatorApp.swift
//  Signator
//
//  Created by Scott Francis on 4/13/25.
//

import SwiftUI
import AppIntents

@main
struct SignatorApp: App {

    init() {
        // Register the App Shortcuts so their phrases work from Siri and
        // Spotlight as soon as the app has been launched once.
        SignatorAppShortcuts.updateAppShortcutParameters()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                // Shared UI in Common/ adapts on this; without it the environment
                // default (.thesis) would put thesis chrome in the wallet.
                .environment(\.clientApp, .signator)
        }
    }
}

// MARK: - System entry points ("Create me a 451 persona")
//
// An App Intent exposed as an App Shortcut, so Siri, Spotlight, the Shortcuts
// app, and the Action button can launch the app straight into persona
// creation with no tapping. "451" works in the spoken phrases because
// Info.plist registers it as an alternative app name (INAlternativeAppNames),
// so \(.applicationName) matches both "Signator" and "451".

/// Hands a system intent to whatever screen can honor it. The intent's
/// perform() runs in-process once the app is frontmost — cold launches
/// included, perform() fires after the UI is up — so views observe the
/// router's `pending` value and consume it.
@MainActor
final class Agent451IntentRouter: ObservableObject {
    static let shared = Agent451IntentRouter()

    enum Directive: Equatable {
        case createPersona
        /// Open a consent form (or other open-signing document) by access code.
        case signConsent(code: String)
    }

    @Published var pending: Directive?

    private init() {}
}

struct CreatePersonaIntent: AppIntent {
    static let title: LocalizedStringResource = "Create a Persona"
    static let description = IntentDescription(
        "Starts creating a persona — your verifiable signing identity.",
        categoryName: "Personas"
    )
    /// Creation must finish in the app: it ends in Secure Enclave key
    /// generation and a permanent handle the user has to ratify in person.
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        Agent451IntentRouter.shared.pending = .createPersona
        return .result()
    }
}

struct SignatorAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: CreatePersonaIntent(),
            phrases: [
                "Create me a \(.applicationName) persona",
                "Create a \(.applicationName) persona",
                "Create a persona in \(.applicationName)",
                "Make me a \(.applicationName) persona",
                "Set up my \(.applicationName) persona",
            ],
            shortTitle: "Create Persona",
            systemImageName: "person.crop.circle.badge.plus"
        )
    }
}
