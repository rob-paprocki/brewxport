import CryptoKit
import Foundation
import Testing
import BrewxPortCore
@testable import BrewxPortRun

/// The download-verify-stage pipeline with fake `Download` and `Run` seams. The codesign and spctl answers are real
/// captures from the public 0.8.3 zip (Fixtures/selfupdate); the pieces that have to touch disk (staging, unpacking
/// layout, Info.plist) are real files in a temporary folder.
@Suite struct SelfUpdatePackageTests {
    static let team = "ABCDE12345"
    static let payload = Data("pretend this is a zip".utf8)

    /// A fixture's output and exit code, split the way the Run seam returns them.
    static func capture(_ name: String) throws -> (Int32, String) {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/selfupdate/\(name).txt")
        let text = try String(contentsOf: url, encoding: .utf8)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        while lines.last == "" { lines.removeLast() }
        let last = String(lines.removeLast())
        precondition(last.hasPrefix("exit="), "fixture \(name) lacks its exit line")
        return (Int32(last.dropFirst(5))!, lines.joined(separator: "\n"))
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    final class LogSink: @unchecked Sendable {
        private let lock = NSLock()
        private var _lines: [String] = []
        func add(_ line: String) { lock.withLock { _lines.append(line) } }
        var lines: [String] { lock.withLock { _lines } }
    }

    final class World: @unchecked Sendable {
        let root: URL
        var staging: URL { root.appendingPathComponent("staging") }
        var offerVersion = "0.8.4"
        var zipURL = URL(
            string: "https://github.com/rob-paprocki/brewxport/releases/download/v0.8.4/BrewxPort-0.8.4.zip")!
        var declaredSize = SelfUpdatePackageTests.payload.count
        var digest = SelfUpdatePackageTests.sha256(SelfUpdatePackageTests.payload)
        var served = SelfUpdatePackageTests.payload
        var downloadError: Error?
        /// What ditto leaves in the unpack folder: app folder names, and the version in the first one's Info.plist.
        var unpacked = ["BrewxPort.app"]
        var appVersion = "0.8.4"
        var dittoCode: Int32 = 0
        var codesign = ("codesign-verify", nil as (Int32, String)?)
        var requirement = ("codesign-requirement-ok", nil as (Int32, String)?)
        var spctl = ("spctl-exec", nil as (Int32, String)?)
        private let lock = NSLock()
        private var _calls: [(String, [String])] = []
        private var _downloads: [(URL, Int)] = []

        var calls: [(String, [String])] { lock.withLock { _calls } }
        var downloads: [(URL, Int)] { lock.withLock { _downloads } }

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("selfupdate-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        var offer: SelfUpdateOffer {
            SelfUpdateOffer(
                version: offerVersion,
                zip: ReleaseAsset(name: "BrewxPort-\(offerVersion).zip", url: zipURL, sha256: digest,
                                  size: declaredSize),
                releasePage: URL(string: "https://github.com/rob-paprocki/brewxport/releases/tag/v\(offerVersion)")!)
        }

        func package() -> SelfUpdatePackage {
            SelfUpdatePackage(
                download: { url, destination, maxBytes in
                    self.lock.withLock { self._downloads.append((url, maxBytes)) }
                    if let error = self.downloadError { throw error }
                    try self.served.write(to: destination)
                },
                run: { path, arguments in await self.fakeRun(path, arguments) },
                staging: staging)
        }

        func prepare(running: String = "0.8.3", log: @escaping @Sendable (String) -> Void = { _ in })
            async throws(SelfUpdateError) -> URL {
            try await package().prepare(offer, running: running, team: SelfUpdatePackageTests.team, log: log)
        }

        /// Everything left in the staging folder (the folder itself may exist, empty).
        var leftovers: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? []).sorted()
        }

        private func fakeRun(_ path: String, _ arguments: [String]) async -> (Int32, String) {
            lock.withLock { _calls.append((path, arguments)) }
            switch path {
            case "/usr/bin/ditto":
                guard dittoCode == 0, let destination = arguments.last else { return (dittoCode, "ditto: failed") }
                for (index, name) in unpacked.enumerated() {
                    let app = URL(fileURLWithPath: destination).appendingPathComponent(name)
                    let contents = app.appendingPathComponent("Contents")
                    try? FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
                    guard index == 0 else { continue }
                    let info: [String: Any] = ["CFBundleShortVersionString": appVersion]
                    try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                        .write(to: contents.appendingPathComponent("Info.plist"))
                }
                return (0, "")
            case "/usr/bin/codesign":
                let (name, override) = arguments.contains { $0.hasPrefix("-R=") } ? requirement : codesign
                return override ?? ((try? SelfUpdatePackageTests.capture(name)) ?? (-1, "missing fixture"))
            case "/usr/sbin/spctl":
                return spctl.1 ?? ((try? SelfUpdatePackageTests.capture(spctl.0)) ?? (-1, "missing fixture"))
            default:
                return (127, "unexpected \(path)")
            }
        }
    }

    // MARK: the happy path

    @Test func verifiedZipIsStaged() async throws {
        let world = try World()
        let logged = LogSink()
        let app = try await world.prepare { logged.add($0) }
        #expect(app.lastPathComponent == "BrewxPort.app")
        #expect(app.path.hasPrefix(world.staging.path + "/"))
        #expect(FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/Info.plist").path))
        #expect(!logged.lines.isEmpty)

        // The exact commands, in order, with the requirement built from the team the running app is signed by.
        let requirement = try #require(
            CodeIdentity.requirement(identifier: "com.brewxport.app", team: SelfUpdatePackageTests.team))
        let calls = world.calls
        #expect(calls.map(\.0) == ["/usr/bin/ditto", "/usr/bin/codesign", "/usr/bin/codesign", "/usr/sbin/spctl"])
        #expect(calls[0].1.prefix(2) == ["-x", "-k"])
        #expect(calls[0].1[2].hasSuffix("/BrewxPort-0.8.4.zip"))
        #expect(calls[1].1 == ["--verify", "--deep", "--strict", "-R=\(requirement)", app.path])
        #expect(calls[2].1 == ["--verify", "--deep", "--strict", "--verbose=2", app.path])
        #expect(calls[3].1 == ["-a", "-vvv", "-t", "exec", app.path])
        #expect(world.downloads.first?.1 == world.declaredSize)

        // Staging is private to whoever made it.
        var info = stat()
        #expect(stat(world.staging.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o700)
        #expect(info.st_uid == geteuid())
    }

    @Test func fileFeedZipIsCopiedWithTheSameChecks() async throws {
        let world = try World()
        let zip = world.root.appendingPathComponent("feed.zip")
        try World.payloadData.write(to: zip)
        world.zipURL = zip
        _ = try await world.prepare()
        #expect(world.downloads.isEmpty)

        let big = try World()
        let bigZip = big.root.appendingPathComponent("feed.zip")
        try Data(repeating: 1, count: 100).write(to: bigZip)
        big.zipURL = bigZip
        big.declaredSize = 10
        big.digest = SelfUpdatePackageTests.sha256(Data(repeating: 1, count: 100))
        await #expect(throws: SelfUpdateError.size) { try await big.prepare() }

        let wrong = try World()
        let wrongZip = wrong.root.appendingPathComponent("feed.zip")
        try Data("other".utf8).write(to: wrongZip)
        wrong.zipURL = wrongZip
        wrong.declaredSize = 5
        await #expect(throws: SelfUpdateError.digest) { try await wrong.prepare() }
        #expect(wrong.leftovers.isEmpty)
    }

    // MARK: download

    @Test func digestMismatchRefused() async throws {
        let world = try World()
        world.served = Data("tampered zip".utf8)
        await #expect(throws: SelfUpdateError.digest) { try await world.prepare() }
        #expect(world.calls.isEmpty)
    }

    @Test func oversizedRefused() async throws {
        // A release that claims more than the cap is refused before anything is fetched.
        let claims = try World()
        claims.declaredSize = SelfUpdatePackage.maxZipBytes + 1
        await #expect(throws: SelfUpdateError.size) { try await claims.prepare() }
        #expect(claims.downloads.isEmpty)

        // A download capped at the declared size reports it as the size error too.
        let streamed = try World()
        streamed.downloadError = LimitedFileWriter.tooLarge
        await #expect(throws: SelfUpdateError.size) { try await streamed.prepare() }

        // A seam that ignores its cap and writes more than was declared is caught afterwards.
        let ignoring = try World()
        ignoring.served = World.payloadData + Data([0])
        await #expect(throws: SelfUpdateError.size) { try await ignoring.prepare() }
        #expect(ignoring.calls.isEmpty)
    }

    @Test func downloadFailureIsANetworkError() async throws {
        let world = try World()
        world.downloadError = URLError(.notConnectedToInternet)
        do {
            _ = try await world.prepare()
            Issue.record("expected a throw")
        } catch {
            guard case .network = error else { Issue.record("expected .network, got \(error)"); return }
        }
        #expect(world.leftovers.isEmpty)
    }

    // MARK: unpack

    @Test func unpackNotExactlyOneAppRefused() async throws {
        for names in [[String](), ["BrewxPort.app", "Other.app"], ["Other.app"], ["BrewxPort.app", "README.txt"]] {
            let world = try World()
            world.unpacked = names
            do {
                _ = try await world.prepare()
                Issue.record("expected a throw for \(names)")
            } catch {
                guard case .unpack = error else { Issue.record("expected .unpack, got \(error)"); continue }
            }
            #expect(world.leftovers.isEmpty)
        }
        let failing = try World()
        failing.dittoCode = 1
        do {
            _ = try await failing.prepare()
            Issue.record("expected a throw")
        } catch {
            guard case .unpack = error else { Issue.record("expected .unpack, got \(error)"); return }
        }
    }

    @Test func symlinkedAppRefused() async throws {
        // The only entry has the right name but is a link to somewhere else.
        let world = try World()
        world.unpacked = []
        let package = SelfUpdatePackage(
            download: { _, destination, _ in try World.payloadData.write(to: destination) },
            run: { _, arguments in
                if let destination = arguments.last, arguments.first == "-x" {
                    try? FileManager.default.createSymbolicLink(
                        atPath: destination + "/BrewxPort.app", withDestinationPath: "/Applications")
                }
                return (0, "")
            },
            staging: world.staging)
        do {
            _ = try await package.prepare(
                world.offer, running: "0.8.3", team: SelfUpdatePackageTests.team, log: { _ in })
            Issue.record("expected a throw")
        } catch {
            guard case .unpack = error else { Issue.record("expected .unpack, got \(error)"); return }
        }
        #expect(world.leftovers.isEmpty)
    }

    // MARK: signature and notarization

    @Test func invalidSignatureRefused() async throws {
        let world = try World()
        world.codesign.1 = (1, "/STAGING/BrewxPort.app: a sealed resource is missing or invalid")
        do {
            _ = try await world.prepare()
            Issue.record("expected a throw")
        } catch {
            guard case .signature(let text) = error else { Issue.record("got \(error)"); return }
            #expect(text.contains("sealed resource"))
        }
        #expect(world.leftovers.isEmpty)
    }

    @Test func wrongTeamRefused() async throws {
        let world = try World()
        world.requirement.0 = "codesign-requirement-wrongteam"
        do {
            _ = try await world.prepare()
            Issue.record("expected a throw")
        } catch {
            guard case .signature(let text) = error else { Issue.record("got \(error)"); return }
            #expect(text.contains("failed to satisfy"))
        }
        #expect(world.leftovers.isEmpty)
    }

    @Test func aTeamThatIsNotATeamIdIsRefusedWithoutRunningAnything() async throws {
        let world = try World()
        do {
            _ = try await world.package().prepare(world.offer, running: "0.8.3", team: "x\" or true", log: { _ in })
            Issue.record("expected a throw")
        } catch {
            guard case .signature = error else { Issue.record("got \(error)"); return }
        }
        #expect(world.calls.isEmpty)
        #expect(world.leftovers.isEmpty)
    }

    @Test func notNotarizedRefused() async throws {
        for answer in [(3, "/STAGING/BrewxPort.app: rejected\nsource=no usable signature"),
                       (0, "/STAGING/BrewxPort.app: accepted\nsource=Developer ID"),
                       (0, "")] as [(Int32, String)] {
            let world = try World()
            world.spctl.1 = answer
            await #expect(throws: SelfUpdateError.notNotarized) { try await world.prepare() }
            #expect(world.leftovers.isEmpty)
        }
    }

    /// Ruling R16: a staged app that waited is checked again before the swap, by its seal and version alone.
    @Test func recheckBeforeTheSwap() async throws {
        let world = try World()
        let app = try await world.prepare()
        let before = world.calls.count
        try await world.package().recheck(app, version: "0.8.4", team: SelfUpdatePackageTests.team)
        let requirement = try #require(
            CodeIdentity.requirement(identifier: "com.brewxport.app", team: SelfUpdatePackageTests.team))
        let calls = Array(world.calls.dropFirst(before))
        #expect(calls.map(\.0) == ["/usr/bin/codesign"])
        #expect(calls.first?.1 == ["--verify", "--deep", "--strict", "-R=\(requirement)", app.path])
        // A file changed or gone since (the seal no longer holds), or a team that isn't the running one: refused.
        world.requirement.0 = "codesign-requirement-wrongteam"
        do {
            try await world.package().recheck(app, version: "0.8.4", team: SelfUpdatePackageTests.team)
            Issue.record("expected a throw")
        } catch {
            guard case .signature(let text) = error else { Issue.record("got \(error)"); return }
            #expect(text.contains("failed to satisfy"))
        }
        // Another version than the one verified, or no readable one.
        world.requirement.0 = "codesign-requirement-ok"
        do {
            try await world.package().recheck(app, version: "0.8.5", team: SelfUpdatePackageTests.team)
            Issue.record("expected a throw")
        } catch {
            guard case .versionMismatch = error else { Issue.record("got \(error)"); return }
        }
        try FileManager.default.removeItem(at: app.appendingPathComponent("Contents/Info.plist"))
        await #expect(throws: SelfUpdateError.versionMismatch("The update has no readable version.")) {
            try await world.package().recheck(app, version: "0.8.4", team: SelfUpdatePackageTests.team)
        }
        // Without a team nothing is run.
        let runs = world.calls.count
        await #expect(throws: (any Error).self) {
            try await world.package().recheck(app, version: "0.8.4", team: "")
        }
        #expect(world.calls.count == runs)
    }

    // MARK: versions

    @Test func versionMismatchRefused() async throws {
        let world = try World()
        world.appVersion = "0.8.5"
        do {
            _ = try await world.prepare()
            Issue.record("expected a throw")
        } catch {
            guard case .versionMismatch = error else { Issue.record("got \(error)"); return }
        }
        #expect(world.leftovers.isEmpty)
    }

    @Test func olderThanRunningRefused() async throws {
        for (offered, running) in [("0.8.3", "0.8.3"), ("0.8.2", "0.8.3"), ("0.8.4-beta.1", "0.8.3")] {
            let world = try World()
            world.offerVersion = offered
            world.appVersion = offered
            await #expect(throws: SelfUpdateError.notNewer) { try await world.prepare(running: running) }
            #expect(world.downloads.isEmpty)
            #expect(world.leftovers.isEmpty)
        }
    }

    // MARK: cleanup

    @Test func stagingRemovedOnEveryFailure() async throws {
        let failures: [(String, (World) -> Void)] = [
            ("download", { $0.downloadError = URLError(.timedOut) }),
            ("digest", { $0.served = Data("x".utf8) }),
            ("unpack", { $0.unpacked = [] }),
            ("signature", { $0.codesign.1 = (1, "bad") }),
            ("requirement", { $0.requirement.1 = (3, "failed to satisfy") }),
            ("notarization", { $0.spctl.1 = (3, "rejected") }),
            ("version", { $0.appVersion = "9.9.9" }),
        ]
        for (name, setUp) in failures {
            let world = try World()
            setUp(world)
            do {
                _ = try await world.prepare()
                Issue.record("\(name): expected a throw")
            } catch {}
            #expect(world.leftovers.isEmpty, "\(name) left \(world.leftovers)")
        }
    }

    @Test func stagingMustBeOurOwnPlainFolder() async throws {
        let world = try World()
        let elsewhere = world.root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: world.staging, withDestinationURL: elsewhere)
        do {
            _ = try await world.prepare()
            Issue.record("expected a throw")
        } catch {
            guard case .cantUpdate = error else { Issue.record("got \(error)"); return }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
        #expect(world.downloads.isEmpty)
    }

    @Test func errorsHaveReadableMessages() {
        let all: [SelfUpdateError] = [
            .network("n"), .size, .digest, .unpack("u"), .signature("s"), .notNotarized, .versionMismatch("v"),
            .notNewer, .cantUpdate("c"), .swapFailed("w"),
        ]
        for error in all {
            #expect(!error.message.isEmpty)
            #expect(!error.message.contains("—"))
        }
    }
}

extension SelfUpdatePackageTests.World {
    static var payloadData: Data { SelfUpdatePackageTests.payload }
}
