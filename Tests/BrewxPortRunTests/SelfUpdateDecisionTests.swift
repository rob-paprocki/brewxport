import Foundation
import Testing
import BrewxPortCore
@testable import BrewxPortRun

@Suite struct SelfUpdateDecisionTests {
    static func capturedData() throws -> Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/selfupdate/latest-v0.8.3.json")
        return try Data(contentsOf: url)
    }

    static func captured() throws -> GitHubRelease {
        try GitHubRelease.decode(capturedData())
    }

    /// The capture retagged as `tag`, with its zip renamed to match.
    static func retagged(_ tag: String) throws -> GitHubRelease {
        var release = try captured()
        release.tag = tag
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        release.assets = release.assets.map {
            var asset = $0
            if asset.name.hasSuffix(".zip") { asset.name = "BrewxPort-\(version).zip" }
            return asset
        }
        return release
    }

    @Test func offersNewerZip() throws {
        let offer = try #require(SelfUpdateDecision.offer(from: Self.captured(), running: "0.8.2"))
        #expect(offer.version == "0.8.3")
        #expect(offer.zip.name == "BrewxPort-0.8.3.zip")
        #expect(offer.zip.sha256.count == 64)
        #expect(offer.releasePage.absoluteString == "https://github.com/rob-paprocki/brewxport/releases/tag/v0.8.3")
    }

    @Test func noOfferForSameOrOlder() throws {
        let release = try Self.captured()
        #expect(SelfUpdateDecision.offer(from: release, running: "0.8.3") == nil)
        #expect(SelfUpdateDecision.offer(from: release, running: "0.9.0") == nil)
        #expect(SelfUpdateDecision.offer(from: release, running: "not a version") == nil)
    }

    @Test func noOfferForPrerelease() throws {
        var release = try Self.captured()
        release.prerelease = true
        #expect(SelfUpdateDecision.offer(from: release, running: "0.8.2") == nil)
        release.prerelease = false
        release.draft = true
        #expect(SelfUpdateDecision.offer(from: release, running: "0.8.2") == nil)
        // A pre-release tag on a release GitHub didn't flag.
        let beta = try Self.retagged("v0.9.0-beta.1")
        #expect(SelfUpdateDecision.offer(from: beta, running: "0.8.2") == nil)
    }

    @Test func noOfferWithoutZipOrDigest() throws {
        var release = try Self.captured()
        release.assets.removeAll { $0.name.hasSuffix(".zip") }
        #expect(SelfUpdateDecision.offer(from: release, running: "0.8.2") == nil)

        // A zip with no digest is dropped by decode, so the decoded release has no zip either.
        var text = try #require(String(data: Self.capturedData(), encoding: .utf8))
        text = text.replacingOccurrences(of: "\"digest\"", with: "\"digestX\"")
        let stripped = try GitHubRelease.decode(Data(text.utf8))
        #expect(SelfUpdateDecision.offer(from: stripped, running: "0.8.2") == nil)

        // A zip for some other version doesn't count.
        var wrong = try Self.captured()
        wrong.tag = "v0.8.4"
        #expect(SelfUpdateDecision.offer(from: wrong, running: "0.8.2") == nil)
    }

    @Test func tagWithShortVersion() throws {
        let release = try Self.retagged("v1.0")
        #expect(SelfUpdateDecision.offer(from: release, running: "1.0.0") == nil)
        #expect(SelfUpdateDecision.offer(from: release, running: "0.9.9")?.version == "1.0")
    }

    @Test func overrideOnlyFileURLs() async throws {
        let seen = URLBox()
        let data = try Self.capturedData()
        let fetch: EngineSetupRunner.Fetch = { url in seen.set(url); return data }

        let remote = URL(string: "https://example.com/feed.json")
        let ignored = SelfUpdateSource(fetch: fetch, feedOverride: remote)
        _ = try await ignored.latest(running: "0.8.2")
        #expect(seen.value == SelfUpdateSource.apiURL)
        #expect(ignored.feedURL == SelfUpdateSource.apiURL)

        let local = URL(fileURLWithPath: "/tmp/feed.json")
        let used = SelfUpdateSource(fetch: fetch, feedOverride: local)
        let offer = try await used.latest(running: "0.8.2")
        #expect(seen.value == local)
        #expect(offer?.version == "0.8.3")
    }

    @Test func fileOverrideAcceptsFileAssetURLs() async throws {
        var text = try #require(String(data: Self.capturedData(), encoding: .utf8))
        text = text.replacingOccurrences(
            of: "https://github.com/rob-paprocki/brewxport/releases/download/v0.8.3/BrewxPort-0.8.3.zip",
            with: "file:///tmp/BrewxPort-0.8.3.zip")
        let data = Data(text.utf8)
        let local = URL(fileURLWithPath: "/tmp/feed.json")
        let viaFile = SelfUpdateSource(fetch: { _ in data }, feedOverride: local)
        #expect(try await viaFile.latest(running: "0.8.2")?.zip.url.isFileURL == true)
        // Without an override a file asset URL is dropped as before.
        let viaApi = SelfUpdateSource(fetch: { _ in data }, feedOverride: nil)
        #expect(try await viaApi.latest(running: "0.8.2") == nil)
    }

    @Test func fetchErrorsPropagate() async {
        struct Boom: Error {}
        let source = SelfUpdateSource(fetch: { _ in throw Boom() }, feedOverride: nil)
        await #expect(throws: Boom.self) { _ = try await source.latest(running: "0.8.2") }
    }

    // MARK: Location

    static let applications = URL(fileURLWithPath: "/Applications/BrewxPort.app")

    static let home = URL(fileURLWithPath: "/Users/me")

    static func facts(bundle: URL = applications, translocated: Bool = false, quarantined: Bool = false,
                      readOnlyVolume: Bool = false, ownerUID: uid_t = 501, userUID: uid_t = 501,
                      parentWritable: Bool = true, bundleWritable: Bool = true, home: URL? = home) -> BundleFacts {
        BundleFacts(bundle: bundle, translocated: translocated, quarantined: quarantined,
                    readOnlyVolume: readOnlyVolume, ownerUID: ownerUID, userUID: userUID,
                    parentWritable: parentWritable, bundleWritable: bundleWritable, home: home)
    }

    @Test func locationsThatCantUpdate() {
        let reason = SelfUpdateLocation.moveToApplications
        let downloads = URL(fileURLWithPath: "/Users/me/Downloads/BrewxPort.app")
        let cases: [BundleFacts] = [
            Self.facts(translocated: true),
            Self.facts(bundle: downloads, quarantined: true),
            Self.facts(readOnlyVolume: true),
            Self.facts(bundle: downloads, parentWritable: false),
            Self.facts(bundle: downloads, bundleWritable: false),
            Self.facts(bundle: URL(fileURLWithPath: "/opt/BrewxPort.app"), ownerUID: 0),
            Self.facts(bundle: URL(fileURLWithPath: "/Users/me/BrewxPort.app"), ownerUID: 502),
            Self.facts(translocated: true, ownerUID: 0, parentWritable: false, bundleWritable: false),
        ]
        for facts in cases {
            #expect(SelfUpdateLocation.classify(facts) == .cantUpdate(reason: reason))
        }
        #expect(reason.contains("Applications"))
        // Already in Applications but another account's: its own advice (`copyInApplicationsThisAccountCantReplace`).
        #expect(SelfUpdateLocation.classify(Self.facts(ownerUID: 502))
                == .cantUpdate(reason: SelfUpdateLocation.notThisAccounts))
    }

    /// Ruling R24: a copy already in Applications that this account can't replace, and that isn't the system's, isn't
    /// told to move to Applications. On a Mac with more than one account, another account usually installed it.
    @Test func copyInApplicationsThisAccountCantReplace() {
        let reason = SelfUpdateLocation.notThisAccounts
        let homeApplications = URL(fileURLWithPath: "/Users/me/Applications/BrewxPort.app")
        let cases: [BundleFacts] = [
            // Another account's copy, in /Applications or (oddly) in this person's own ~/Applications.
            Self.facts(ownerUID: 502),
            Self.facts(ownerUID: 502, parentWritable: false, bundleWritable: false),
            Self.facts(bundle: homeApplications, ownerUID: 502),
            // This account's own copy in a folder it can't write to (a standard account), or a copy it can't write.
            Self.facts(parentWritable: false),
            Self.facts(bundleWritable: false),
            // Approved, so the quarantine flag doesn't count in Applications.
            Self.facts(quarantined: true, ownerUID: 502),
        ]
        for facts in cases {
            #expect(SelfUpdateLocation.classify(facts) == .cantUpdate(reason: reason), "\(facts)")
        }
        #expect(!reason.contains("Move BrewxPort"))
        // Everything else keeps the advice to move it: elsewhere, renamed, another person's home, a root-owned copy
        // that isn't the system's (or one when running as root), a read-only volume, or a home that isn't known.
        let move = SelfUpdateLocation.cantUpdate(reason: SelfUpdateLocation.moveToApplications)
        let others: [BundleFacts] = [
            Self.facts(bundle: URL(fileURLWithPath: "/Users/me/BrewxPort.app"), ownerUID: 502),
            Self.facts(bundle: URL(fileURLWithPath: "/Applications/BrewxPort 2.app"), ownerUID: 502),
            Self.facts(bundle: URL(fileURLWithPath: "/Users/other/Applications/BrewxPort.app"), ownerUID: 502),
            Self.facts(bundle: homeApplications, ownerUID: 0),
            Self.facts(ownerUID: 0, userUID: 0, parentWritable: false),
            Self.facts(readOnlyVolume: true, ownerUID: 502),
            Self.facts(bundle: homeApplications, ownerUID: 502, home: nil),
        ]
        for facts in others {
            #expect(SelfUpdateLocation.classify(facts) == move, "\(facts)")
        }
    }

    @Test func rootOwnedApplicationsIsSystemOwned() {
        let facts = Self.facts(ownerUID: 0, parentWritable: false, bundleWritable: false)
        #expect(SelfUpdateLocation.classify(facts) == .systemOwned(Self.applications))
    }

    @Test func userOwnedWritableIsUserOwned() {
        #expect(SelfUpdateLocation.classify(Self.facts()) == .userOwned(Self.applications))
        let home = URL(fileURLWithPath: "/Users/me/Applications/BrewxPort.app")
        #expect(SelfUpdateLocation.classify(Self.facts(bundle: home)) == .userOwned(home))
    }

    @Test func approvedQuarantinedCopyInApplicationsStillUpdates() {
        #expect(SelfUpdateLocation.classify(Self.facts(quarantined: true)) == .userOwned(Self.applications))
        let root = Self.facts(quarantined: true, ownerUID: 0, parentWritable: false, bundleWritable: false)
        #expect(SelfUpdateLocation.classify(root) == .systemOwned(Self.applications))
        let home = URL(fileURLWithPath: "/Users/me/Applications/BrewxPort.app")
        #expect(SelfUpdateLocation.classify(Self.facts(bundle: home, quarantined: true)) == .userOwned(home))
        // Translocated is still refused, quarantine flag or not.
        #expect(SelfUpdateLocation.classify(Self.facts(translocated: true, quarantined: true))
                == .cantUpdate(reason: SelfUpdateLocation.moveToApplications))
    }

    @Test func translocatedPathIsDetected() {
        let moved = URL(fileURLWithPath: "/private/var/folders/ab/cd/AppTranslocation/1234/d/BrewxPort.app")
        #expect(SelfUpdateLocation.pathIsTranslocated(moved))
        #expect(!SelfUpdateLocation.pathIsTranslocated(Self.applications))
    }
}

private final class URLBox: @unchecked Sendable {
    private let lock = NSLock()
    private var url: URL?
    func set(_ new: URL) { lock.withLock { url = new } }
    var value: URL? { lock.withLock { url } }
}
