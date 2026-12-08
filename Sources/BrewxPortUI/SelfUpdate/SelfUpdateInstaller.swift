import Foundation
import BrewxPortCore
import BrewxPortRun

/// Updates a BrewxPort the person owns: stage and verify the release in their own caches folder, then swap it over
/// the running bundle. Everything runs in this process as the person, with no password and no helper.
public struct SelfUpdateInstaller: SelfUpdateInstalling {
    /// Downloads, verifies and stages `offer`; returns the staged app inside a work folder the installer removes.
    public typealias Prepare = @Sendable (_ offer: SelfUpdateOffer, _ running: String,
                                          _ log: @Sendable (String) -> Void) async throws(SelfUpdateError) -> URL
    /// Checks a staged app again before it's swapped in (`SelfUpdatePackage.recheck`).
    public typealias Recheck = @Sendable (_ app: URL, _ version: String) async throws(SelfUpdateError) -> Void
    /// Puts the staged app at `destination`. A throw almost always leaves the old app there, but `replaceItemAt` can
    /// throw after the exchange too; the run's end then finds the new version installed and restarts (ruling R23).
    public typealias Swap = @Sendable (_ destination: URL, _ staged: URL) throws -> Void

    private let bundle: URL
    private let running: String
    private let stage: Prepare
    private let recheck: Recheck
    private let replace: Swap

    public init(bundle: URL, running: String, prepare: @escaping Prepare, recheck: @escaping Recheck,
                swap: @escaping Swap = swapAsUser) {
        self.bundle = bundle
        self.running = running
        self.stage = prepare
        self.recheck = recheck
        self.replace = swap
    }

    /// `~/Library/Caches/com.brewxport.app/SelfUpdate`, where the zip and the unpacked app wait (0700, made by
    /// `SelfUpdatePackage`).
    public static var stagingFolder: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches")
        return caches.appendingPathComponent(CodeIdentity.appIdentifier).appendingPathComponent("SelfUpdate")
    }

    /// Removes everything in staging. Only at launch, before anything is prepared: a staged update never outlives
    /// the copy that verified it, and an earlier launch may have quit with one waiting.
    public static func clearStaging(_ folder: URL = stagingFolder) {
        try? FileManager.default.removeItem(at: folder)
    }

    /// The running app's own bundle and version, checked against its own team. Without a team (an unsigned build)
    /// `prepare` gets an empty one and refuses before downloading anything.
    public static func live(onOutput: @escaping @Sendable (OutputEvent) -> Void) -> SelfUpdateInstaller {
        let staging = stagingFolder
        let package = SelfUpdatePackage.live(staging: staging, onOutput: onOutput)
        let team = CodeIdentity.ownTeamIdentifier() ?? ""
        return SelfUpdateInstaller(
            bundle: Bundle.main.bundleURL,
            running: BundleFile.appVersion(Bundle.main.infoDictionary),
            prepare: { offer, running, log throws(SelfUpdateError) -> URL in
                // `SelfUpdatePackage` makes only the last folder, and Caches may not have ours yet.
                try? FileManager.default.createDirectory(
                    at: staging.deletingLastPathComponent(), withIntermediateDirectories: true)
                return try await package.prepare(offer, running: running, team: team, log: log)
            },
            recheck: { app, version throws(SelfUpdateError) in
                try await package.recheck(app, version: version, team: team)
            })
    }

    public func install(_ offer: SelfUpdateOffer, log: @Sendable (String) -> Void) async throws(SelfUpdateError) {
        let app = try await stage(offer, running, log)
        let staged = StagedSelfUpdate(version: offer.version, app: app)
        defer { discard(staged) }
        guard !Task.isCancelled else {
            throw .cantUpdate("The update was stopped before BrewxPort was replaced.")
        }
        try swapIn(staged, log: log)
    }

    public func prepare(_ offer: SelfUpdateOffer, log: @Sendable (String) -> Void) async throws(SelfUpdateError)
        -> StagedSelfUpdate {
        StagedSelfUpdate(version: offer.version, app: try await stage(offer, running, log))
    }

    /// The staged copy may have waited a while, so it's checked again first (`recheck`). Its work folder goes
    /// whatever happens.
    public func swap(_ staged: StagedSelfUpdate, log: @Sendable (String) -> Void) async throws(SelfUpdateError) {
        defer { discard(staged) }
        try await recheck(staged.app, staged.version)
        try swapIn(staged, log: log)
    }

    public func discard(_ staged: StagedSelfUpdate) {
        try? FileManager.default.removeItem(at: staged.workFolder)
    }

    private func swapIn(_ staged: StagedSelfUpdate, log: @Sendable (String) -> Void) throws(SelfUpdateError) {
        log("Installing BrewxPort \(staged.version)…")
        do {
            try replace(bundle, staged.app)
        } catch {
            throw .swapFailed(SelfUpdateError.swapFailedText + error.localizedDescription)
        }
        log("BrewxPort \(staged.version) is installed.")
    }

    /// The helper's swap with the person as owner: the same bit and ACL stripping and rename-based replacement, so
    /// a tampered zip can't leave the person's app writable by others and a failure keeps the old app.
    public static func swapAsUser(_ destination: URL, _ staged: URL) throws {
        try HelperAppReplacer.swapIn(staged, at: destination, owner: geteuid(), group: getegid())
    }
}
