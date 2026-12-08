import Foundation
import BrewxPortCore

/// A newer BrewxPort that can be installed: its version (the tag without `v`), the zip with the digest GitHub
/// reports for it, and the release's web page.
public struct SelfUpdateOffer: Equatable, Sendable {
    public var version: String
    public var zip: ReleaseAsset
    public var releasePage: URL

    public init(version: String, zip: ReleaseAsset, releasePage: URL) {
        self.version = version
        self.zip = zip
        self.releasePage = releasePage
    }
}

/// Whether a release is an update for the running copy. Pure, so every odd release is a unit test.
public enum SelfUpdateDecision {
    /// Where the release page is when GitHub's response doesn't say.
    static let fallbackPage = "https://github.com/rob-paprocki/brewxport/releases/tag/"

    /// An offer only for a published, final release that is strictly newer than `running` and has the asset named
    /// exactly `BrewxPort-<version>.zip` with a digest (`GitHubRelease.decode` drops assets without one). Anything
    /// else gives nil: a wrong offer would download a file nobody can check, a missing one costs a day.
    public static func offer(from release: GitHubRelease, running: String) -> SelfUpdateOffer? {
        guard !release.prerelease, !release.draft else { return nil }
        let version = release.tag.hasPrefix("v") ? String(release.tag.dropFirst()) : release.tag
        let scheme = EcosystemVersion.Scheme.semver
        guard EcosystemVersion.isValid(version, scheme: scheme),
              !EcosystemVersion.isPrerelease(version, scheme: scheme),
              EcosystemVersion.isValid(running, scheme: scheme),
              EcosystemVersion.compare(version, running, scheme: scheme) == .orderedDescending
        else { return nil }
        let name = "BrewxPort-\(version).zip"
        guard let zip = release.assets.first(where: { $0.name == name }) else { return nil }
        let page = release.htmlURL ?? URL(string: fallbackPage + release.tag)
        guard let page else { return nil }
        return SelfUpdateOffer(version: version, zip: zip, releasePage: page)
    }
}
