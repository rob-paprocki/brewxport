import Foundation
import BrewxPortCore

/// Asks GitHub for the latest release and runs the decision on it.
///
/// The `Fetch` seam is the one Engine Setup uses, so tests feed it a capture and the live one is the same kind of
/// ephemeral, redirect-guarded session.
public struct SelfUpdateSource: Sendable {
    static let apiURL = URL(string: "https://api.github.com/repos/rob-paprocki/brewxport/releases/latest")!

    private let fetch: EngineSetupRunner.Fetch
    /// A `file://` feed for tests; nil means GitHub.
    private let feedOverride: URL?

    /// A feed override that isn't a `file://` URL is ignored, so a stray preference can't point updates elsewhere.
    public init(fetch: @escaping EngineSetupRunner.Fetch, feedOverride: URL?) {
        self.fetch = fetch
        self.feedOverride = feedOverride?.isFileURL == true ? feedOverride : nil
    }

    /// Where the release JSON is read from.
    var feedURL: URL { feedOverride ?? Self.apiURL }

    /// The offer when GitHub's latest release is a newer, installable one; nil when there's nothing to do.
    public func latest(running: String) async throws -> SelfUpdateOffer? {
        let data = try await fetch(feedURL)
        let release = try GitHubRelease.decode(data, allowFileAssets: feedOverride != nil)
        return SelfUpdateDecision.offer(from: release, running: running)
    }

    /// The real thing: HTTPS to `api.github.com` only, no cache, a plain `BrewxPort` User-Agent. A `file://` feed is
    /// read from disk instead.
    public static func live(feedOverride: URL?) -> SelfUpdateSource {
        let configuration = URLSessionConfiguration.ephemeral
        let timeout = EngineSetupRunner.seconds(BrewxPortTimeouts.releaseQuery)
        configuration.timeoutIntervalForRequest = timeout
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        let hosts = EngineSetupNetwork.apiHosts
        return SelfUpdateSource(fetch: { url in
            if url.isFileURL { return try Data(contentsOf: url) }
            guard EngineSetupNetwork.allows(url, hosts: hosts) else { throw EngineSetupNetwork.unexpectedPlace }
            var request = URLRequest(url: url, timeoutInterval: timeout)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
            request.setValue("BrewxPort", forHTTPHeaderField: "User-Agent")
            let guardian = RedirectGuard(hosts: hosts)
            let data: Data, response: URLResponse
            do {
                (data, response) = try await session.data(for: request, delegate: guardian)
            } catch {
                throw guardian.refused ? EngineSetupNetwork.unexpectedPlace : error
            }
            try EngineSetupNetwork.check(response, hosts: hosts, refused: guardian.refused)
            return data
        }, feedOverride: feedOverride)
    }
}
