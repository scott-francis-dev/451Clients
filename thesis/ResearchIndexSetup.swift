//
//  ResearchIndexSetup.swift
//  thesis
//
//  Registers the research index at launch: Server451's 451serve, searched by vectors made on
//  this device (`RemoteResearchIndex`), when this build carries the embedding model.
//
//  For testing. The model is in the app only when `Scripts/bundle-embedding-model.sh` put it
//  there, and the server is `ResearchIndexURL` in user defaults — in a debug build defaulting to
//  a 451serve on this machine:
//
//      defaults write <bundle id> ResearchIndexURL http://127.0.0.1:8452
//
//  Without the model, or in a release build without a URL, nothing is registered and the margin
//  works as before (`ResearchIndexProvider` stays empty; the corpus route answers).
//
//  The Mac's choice between this and corpora downloaded to the Mac, and where those go, is a
//  screen still to be agreed; this is only the cloud half, and no screen.
//

import Foundation

enum ResearchIndexSetup {
    static let urlKey = "ResearchIndexURL"

    static func start() {
        Task.detached(priority: .utility) { await register() }
    }

    static func register() async {
        guard !ResearchIndexProvider.isInstalled else { return }
        let configured = UserDefaults.standard.string(forKey: urlKey).flatMap { $0.isEmpty ? nil : $0 }
        #if DEBUG
        let raw = configured ?? "http://127.0.0.1:8452"
        #else
        guard let raw = configured else {
            log("off — no \(urlKey)")
            return
        }
        #endif
        guard let base = URL(string: raw), ["http", "https"].contains(base.scheme ?? ""), base.host != nil else {
            log("off — \(urlKey) \(raw) isn't an http(s) URL")
            return
        }
        guard #available(iOS 18.0, macOS 15.0, *) else { return }
        do {
            guard let embedder = try await BundledQueryEmbedder.bundled() else {
                log("off — no embedding model in this build (Scripts/bundle-embedding-model.sh)")
                return
            }
            ResearchIndexProvider.register(RemoteResearchIndex(base: base, embedder: embedder))
            log("on — \(base.absoluteString), model loaded in \(String(format: "%.1f", embedder.loadSeconds)) s; drafts are embedded here, only vectors leave")
        } catch {
            log("off — the embedding model didn't load: \(error)")
        }
    }

    static func log(_ message: String) {
        print("🔎 [ResearchIndex] \(message)")
    }
}
