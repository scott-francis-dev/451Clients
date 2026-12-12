//
//  ConceptPackStore.swift
//  Common
//
//  Where the concept pack lives once it stops being a bundle resource.
//
//  The pack shipped inside the app until now — 66 MB of `concepts.sqlite`, committed to the repo
//  and loaded with `Bundle.url(forResource:)`. Three reasons that had to end, none of them about
//  app size:
//
//    1. It is a Wikidata snapshot with a build date. It goes stale on a clock the app-release
//       cycle does not match.
//    2. The known gap — `P279` chains present, `P31` instances absent, so a named instance does
//       not resolve — means the next pack is bigger, not smaller.
//    3. A download can be replaced without shipping a build, which is the only way a corpus
//       correction reaches a user who already installed the app.
//
//  So this type owns the question "where is the pack", and `SQLiteConceptStore.resolved()` is the
//  call sites' way in. An installed pack wins over a bundled one, which is what lets a build keep
//  carrying a pack as a floor while downloads are being built, and lets a download supersede it
//  the moment one lands.
//
//  ── Two iOS rules that are painful to retrofit ─────────────────────────────────────────────
//
//  **Application Support, never Caches.** iOS evicts `Caches` under storage pressure. A pack is
//  rebuildable in principle and irreplaceable in practice — it came off a corpus machine over a
//  download the user waited for — so losing it to a system cleanup would read as the app
//  breaking itself.
//
//  **Excluded from backup.** Otherwise a multi-gigabyte derived index lands in every user's
//  iCloud backup, where it is both useless and conspicuous.
//
//  ── Install is verify-then-swap ────────────────────────────────────────────────────────────
//
//  `install(from:)` opens the candidate through `SQLiteConceptStore` *before* it replaces
//  anything. That is the whole point: the store's `init` reads `meta.surface_normalisation` and
//  refuses a pack this build cannot match, so a bad download is rejected while the working pack
//  is still in place. Writing first and validating afterwards would leave a user with no pack and
//  no way back.
//

import Foundation

public enum ConceptPackStore {

    /// The file name a pack always has, installed or bundled.
    public static let packFileName = "concepts.sqlite"

    /// Subdirectory under Application Support. Namespaced so a future vector index can sit beside
    /// the pack rather than inside it.
    private static let directoryName = "451/ConceptPack"

    public enum Failure: Error, CustomStringConvertible {
        case noApplicationSupport
        case sourceMissing(URL)
        /// The candidate is a file, but not a pack this build can use. Carries the store's own
        /// explanation rather than restating it.
        case rejected(String)
        case couldNotWrite(String)

        public var description: String {
            switch self {
            case .noApplicationSupport:
                return "the system did not give this app an Application Support directory"
            case .sourceMissing(let url):
                return "no file to install at \(url.path)"
            case .rejected(let detail):
                return "that file was not installed as a concept pack: \(detail)"
            case .couldNotWrite(let detail):
                return "the concept pack could not be written into place: \(detail)"
            }
        }
    }

    // MARK: - Locations

    /// The directory installed packs live in, created on demand.
    public static func directory() throws -> URL {
        guard let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw Failure.noApplicationSupport
        }

        let directory = support.appendingPathComponent(directoryName, isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            do {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true
                )
            } catch {
                throw Failure.couldNotWrite("\(directory.path): \(error.localizedDescription)")
            }
            // Set on the directory so anything added later inherits the intent, and set
            // immediately after creation so a backup cannot run in the gap.
            excludeFromBackup(directory)
        }
        return directory
    }

    /// Where an installed pack sits, whether or not one is there.
    public static func installedPackURL() throws -> URL {
        try directory().appendingPathComponent(packFileName)
    }

    /// An installed pack, if one is present. Presence only — openability is
    /// `SQLiteConceptStore`'s business, and a corrupt installed pack must not mask a working
    /// bundled one, which is why `resolve()` below falls through on failure rather than on
    /// absence.
    public static func installedPack() -> URL? {
        guard let url = try? installedPackURL(),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// Every candidate location, best first. Installed beats bundled so a download supersedes
    /// whatever a build shipped with.
    public static func candidates() -> [URL] {
        var urls: [URL] = []
        if let installed = installedPack() { urls.append(installed) }
        if let bundled = SQLiteConceptStore.bundledPackURL() { urls.append(bundled) }
        return urls
    }

    // MARK: - Installing

    /// Validates `source` as a pack and, if it is one, puts it in place.
    ///
    /// `move` is for a file this app owns — a finished download in a temporary directory. Pass
    /// false for anything the user or another process still owns.
    ///
    /// Returns the installed location. Throws without touching the existing pack if the candidate
    /// is not usable.
    @discardableResult
    public static func install(from source: URL, move: Bool = true) throws -> URL {
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw Failure.sourceMissing(source)
        }

        // Verify first. The store's init is the gate: it refuses a pack whose
        // `surface_normalisation` this build cannot match, which is exactly the failure that
        // would otherwise present as "the pack is sparse" rather than "the pack is wrong".
        do {
            _ = try SQLiteConceptStore(url: source)
        } catch {
            throw Failure.rejected(String(describing: error))
        }

        let destination = try installedPackURL()
        let manager = FileManager.default

        // Stage beside the destination, then swap. A partial write over a working pack is the one
        // outcome worth engineering against: the app would start, find a file, and fail to open
        // it, with nothing to fall back to.
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent("concepts.incoming.sqlite")
        try? manager.removeItem(at: staging)

        do {
            if move {
                try manager.moveItem(at: source, to: staging)
            } else {
                try manager.copyItem(at: source, to: staging)
            }
            if manager.fileExists(atPath: destination.path) {
                _ = try manager.replaceItemAt(destination, withItemAt: staging)
            } else {
                try manager.moveItem(at: staging, to: destination)
            }
        } catch {
            try? manager.removeItem(at: staging)
            throw Failure.couldNotWrite("\(destination.path): \(error.localizedDescription)")
        }

        excludeFromBackup(destination)
        return destination
    }

    /// Removes an installed pack. The app falls back to a bundled one if the build carries one,
    /// and otherwise runs with tagging off — which is a supported state, not a broken one.
    public static func removeInstalledPack() throws {
        guard let url = installedPack() else { return }
        try FileManager.default.removeItem(at: url)
    }

    // MARK: - Backup exclusion

    /// Marks a URL as not worth backing up. Failure is logged, not thrown: an index that ends up
    /// in a backup is untidy, and refusing to install over it would be worse.
    private static func excludeFromBackup(_ url: URL) {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try target.setResourceValues(values)
        } catch {
            print("⚠️ [ConceptPackStore] could not exclude \(url.lastPathComponent) from backup: \(error)")
        }
    }
}
