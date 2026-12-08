import Foundation
import Security
import Testing
import BrewxPortCore
@testable import BrewxPortRun

/// The helper's `replaceApp` checks and swap, run against `HelperAppReplacer` with its seams faked where they would
/// need root or the network. Preparation is the real `SelfUpdatePackage` (fake download and tools, real staging), and
/// the swap tests use the real `HelperAppReplacer.swapIn` on files in a temporary folder.
@Suite struct HelperReplaceAppTests {
    /// One replacement's world: an old app in a temporary Applications folder and seams that record every call.
    final class Rig: @unchecked Sendable {
        let world: SelfUpdatePackageTests.World
        var applications: URL { world.root.appendingPathComponent("Applications") }
        var app: URL { applications.appendingPathComponent("BrewxPort.app") }
        var owner: uid_t? = 0
        var installed: String? = "0.8.3"
        var offer: SelfUpdateOffer?
        var latestError: Error?
        /// Who the real swap hands the new app to. Tests run as a user, so root (0) makes the swap fail part way.
        var swapOwner: uid_t = getuid()
        /// Runs on the staged app just before the real swap.
        var beforeSwap: @Sendable (URL) -> Void = { _ in }
        private let lock = NSLock()
        private var _asked: [String] = []
        private var _swapDestinations: [URL] = []

        var asked: [String] { lock.withLock { _asked } }
        var swapDestinations: [URL] { lock.withLock { _swapDestinations } }

        init() throws {
            world = try SelfUpdatePackageTests.World()
            offer = world.offer
            try Rig.makeApp(at: app, version: "0.8.3", marker: "old")
        }

        static func makeApp(at app: URL, version: String, marker: String) throws {
            let contents = app.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let info: [String: Any] = ["CFBundleShortVersionString": version]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            try Data(marker.utf8).write(to: contents.appendingPathComponent("marker"))
        }

        private func note(_ call: String) { lock.withLock { _asked.append(call) } }

        func replacer() -> HelperAppReplacer {
            HelperAppReplacer(
                owner: { path in
                    self.note("owner \(path)")
                    return self.owner
                },
                installedVersion: { path in
                    self.note("version \(path)")
                    return self.installed
                },
                latest: { running in
                    self.note("latest \(running)")
                    if let error = self.latestError { throw error }
                    return self.offer
                },
                prepare: { offer, running, log throws(SelfUpdateError) -> URL in
                    self.note("prepare \(offer.version) over \(running)")
                    return try await self.world.package().prepare(
                        offer, running: running, team: SelfUpdatePackageTests.team, log: log)
                },
                swap: { destination, staged, beforeExchange in
                    self.note("swap")
                    self.lock.withLock { self._swapDestinations.append(destination) }
                    self.beforeSwap(staged)
                    try HelperAppReplacer.swapIn(staged, at: self.app, owner: self.swapOwner, group: getgid(),
                                                 beforeExchange: beforeExchange)
                })
        }

        func replace(_ version: String = "0.8.4", client: String? = HelperAppReplacer.destination,
                     log: @escaping @Sendable (String) -> Void = { _ in }) async throws(SelfUpdateError) {
            try await replacer().replace(version: version, client: client, log: log)
        }

        /// The version and marker of whatever is at the app's place now.
        var appVersion: String? {
            let plist = app.appendingPathComponent("Contents/Info.plist")
            guard let data = try? Data(contentsOf: plist),
                  let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { return nil }
            return info["CFBundleShortVersionString"] as? String
        }

        var marker: String? {
            let data = try? Data(contentsOf: app.appendingPathComponent("Contents/marker"))
            return data.map { String(decoding: $0, as: UTF8.self) }
        }

        var oldAppIntact: Bool { appVersion == "0.8.3" && marker == "old" }

        /// Nothing past the cheap checks was touched: no release lookup, no download, no swap.
        var nothingFetched: Bool {
            !asked.contains { $0.hasPrefix("latest") || $0.hasPrefix("prepare") || $0 == "swap" }
                && world.downloads.isEmpty && world.calls.isEmpty
        }
    }

    static func expectCantUpdate(_ rig: Rig, _ version: String = "0.8.4",
                                 client: String? = HelperAppReplacer.destination,
                                 sourceLocation: SourceLocation = #_sourceLocation) async {
        do {
            try await rig.replace(version, client: client)
            Issue.record("expected a refusal for \(version) from \(client ?? "nil")", sourceLocation: sourceLocation)
        } catch {
            guard case .cantUpdate(let text) = error else {
                Issue.record("expected .cantUpdate, got \(error)", sourceLocation: sourceLocation)
                return
            }
            #expect(!text.isEmpty && !text.contains("—"), sourceLocation: sourceLocation)
        }
    }

    // MARK: the happy path

    @Test func replacesTheAppWithTheVerifiedRelease() async throws {
        let rig = try Rig()
        // A group- and world-writable file in the release must not stay writable once it's in a root-owned app, and
        // a link inside it must not lead the walk to files outside.
        let outside = rig.world.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let outsideFile = outside.appendingPathComponent("loose")
        try Data().write(to: outsideFile)
        #expect(chmod(outsideFile.path, 0o666) == 0)
        rig.beforeSwap = { staged in
            _ = chmod(staged.appendingPathComponent("Contents/Info.plist").path, 0o666)
            try? FileManager.default.createSymbolicLink(
                at: staged.appendingPathComponent("Contents/Elsewhere"), withDestinationURL: outside)
        }
        let logged = SelfUpdatePackageTests.LogSink()
        try await rig.replace { logged.add($0) }

        #expect(rig.appVersion == "0.8.4")
        #expect(rig.marker == nil)
        #expect(rig.swapDestinations == [URL(fileURLWithPath: "/Applications/BrewxPort.app")])
        #expect(rig.asked == [
            "owner /Applications/BrewxPort.app", "version /Applications/BrewxPort.app", "latest 0.8.3",
            "prepare 0.8.4 over 0.8.3", "swap", "owner /Applications/BrewxPort.app",
        ])
        #expect(rig.world.leftovers.isEmpty)
        #expect(logged.lines.contains { $0.contains("0.8.4") })

        var info = stat()
        #expect(lstat(rig.app.appendingPathComponent("Contents/Info.plist").path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o644)
        #expect(info.st_uid == getuid())
        #expect(lstat(outsideFile.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o666)
        #expect(lstat(rig.app.appendingPathComponent("Contents/Elsewhere").path, &info) == 0)
        #expect(info.st_mode & S_IFMT == S_IFLNK)
    }

    // MARK: refusals before anything is fetched

    @Test func replaceAppRefusesBadVersionString() async throws {
        let bad = [
            "", "1", "1.2", "1.2.3.beta", "v1.2.3", "1.2.3-beta.1", "1.2.3+build", "1.2.3\n", " 1.2.3", "1.2.3 ",
            "1..3", ".1.2", "1.2.", "1.2.x", "+1.2.3", "-1.2.3", "1.2.3\u{0}", "1.2.3/../..",
            "\u{0661}.\u{0662}.\u{0663}", "1\u{301}.2.3", "\u{FF11}.2.3", "1.2.3\r",
        ]
        for version in bad {
            #expect(!HelperAppReplacer.isPlainVersion(version), "\(version.debugDescription) should be refused")
            let rig = try Rig()
            await Self.expectCantUpdate(rig, version)
            #expect(rig.asked.isEmpty, "\(version.debugDescription) got as far as \(rig.asked)")
            #expect(rig.nothingFetched && rig.oldAppIntact)
        }
        for version in ["0.8.4", "0.0.0", "10.20.30", "1.0.0"] {
            #expect(HelperAppReplacer.isPlainVersion(version))
        }
    }

    @Test func refusesClientOutsideApplications() async throws {
        let elsewhere: [String?] = [
            nil, "", "/Users/someone/Applications/BrewxPort.app", "/Applications/BrewxPort.app/",
            "/Applications/Other.app", "/applications/brewxport.app", "/Applications/../Applications/BrewxPort.app",
            "/private/var/folders/xy/T/AppTranslocation/0000/d/BrewxPort.app", "/Volumes/BrewxPort/BrewxPort.app",
            "/Applications/BrewxPort.app/Contents/MacOS/BrewxPort",
        ]
        for client in elsewhere {
            let rig = try Rig()
            await Self.expectCantUpdate(rig, client: client)
            #expect(rig.asked.isEmpty, "\(client ?? "nil") got as far as \(rig.asked)")
            #expect(rig.nothingFetched && rig.oldAppIntact)
        }
    }

    @Test func refusesUserOwnedBundle() async throws {
        // Owned by a person, or missing / not a plain folder (the live lookup answers nil for a link).
        for owner in [uid_t(501), getuid() == 0 ? 501 : getuid(), nil] as [uid_t?] {
            let rig = try Rig()
            rig.owner = owner
            await Self.expectCantUpdate(rig)
            #expect(rig.asked == ["owner /Applications/BrewxPort.app"])
            #expect(rig.nothingFetched && rig.oldAppIntact)
        }
    }

    /// Ruling R24: the destination is checked again, as root, right before the exchange. If it became a link or a
    /// person's folder after the first check (the download takes a while), the helper refuses as the first check
    /// would, removes its work folder and leaves whatever is there alone.
    @Test func destinationChangedBeforeTheSwapIsRefused() async throws {
        // A folder a person owns now stands at the destination.
        let personal = try Rig()
        personal.beforeSwap = { _ in personal.owner = 501 }
        try await Self.expectRefusedAtTheSwap(personal)
        #expect(personal.oldAppIntact)

        // A link now stands there (the live lookup answers nil for one): it's neither followed nor replaced.
        let linked = try Rig()
        let elsewhere = linked.world.root.appendingPathComponent("Elsewhere/BrewxPort.app")
        try Rig.makeApp(at: elsewhere, version: "0.8.3", marker: "elsewhere")
        linked.beforeSwap = { _ in
            try? FileManager.default.removeItem(at: linked.app)
            try? FileManager.default.createSymbolicLink(at: linked.app, withDestinationURL: elsewhere)
            linked.owner = nil
        }
        try await Self.expectRefusedAtTheSwap(linked)
        var info = stat()
        #expect(lstat(linked.app.path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK)
        #expect(HelperAppReplacer.bundleVersion(elsewhere.path) == "0.8.3")
    }

    /// The swap was reached, the destination was asked about twice (before the download and at the swap), and the
    /// refusal is the first check's.
    static func expectRefusedAtTheSwap(_ rig: Rig, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        do {
            try await rig.replace()
            Issue.record("expected a refusal at the swap", sourceLocation: sourceLocation)
        } catch {
            #expect(error == .cantUpdate(HelperAppReplacer.notSystemOwned), sourceLocation: sourceLocation)
        }
        #expect(rig.asked.contains("swap"), sourceLocation: sourceLocation)
        #expect(rig.asked.filter { $0 == "owner /Applications/BrewxPort.app" }.count == 2, "\(rig.asked)",
                sourceLocation: sourceLocation)
        #expect(rig.world.leftovers.isEmpty, "left \(rig.world.leftovers)", sourceLocation: sourceLocation)
    }

    @Test func liveOwnerLookupWantsARealFolder() throws {
        let rig = try Rig()
        #expect(HelperAppReplacer.plainFolderOwner(rig.app.path) == getuid())
        let link = rig.applications.appendingPathComponent("Link.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: rig.app)
        #expect(HelperAppReplacer.plainFolderOwner(link.path) == nil)
        let file = rig.applications.appendingPathComponent("File.app")
        try Data().write(to: file)
        #expect(HelperAppReplacer.plainFolderOwner(file.path) == nil)
        #expect(HelperAppReplacer.plainFolderOwner(rig.applications.appendingPathComponent("Gone.app").path) == nil)
        #expect(HelperAppReplacer.bundleVersion(rig.app.path) == "0.8.3")
        #expect(HelperAppReplacer.bundleVersion(rig.applications.appendingPathComponent("Gone.app").path) == nil)
    }

    // MARK: the release

    @Test func refusesVersionNotOnRelease() async throws {
        // The release offers another version, or nothing (not newer than the installed copy, or no zip).
        let other = try Rig()
        var newer = other.world.offer
        newer.version = "0.8.5"
        other.offer = newer
        await Self.expectCantUpdate(other)

        let none = try Rig()
        none.offer = nil
        await Self.expectCantUpdate(none)

        for rig in [other, none] {
            #expect(rig.asked.last == "latest 0.8.3")
            #expect(!rig.asked.contains { $0.hasPrefix("prepare") || $0 == "swap" })
            #expect(rig.world.downloads.isEmpty && rig.oldAppIntact)
        }

        // GitHub can't be reached: a network error, and nothing else happens.
        let offline = try Rig()
        offline.latestError = URLError(.notConnectedToInternet)
        do {
            try await offline.replace()
            Issue.record("expected a throw")
        } catch {
            guard case .network = error else { Issue.record("expected .network, got \(error)"); return }
        }
        #expect(!offline.asked.contains { $0.hasPrefix("prepare") || $0 == "swap" })
        #expect(offline.oldAppIntact)

        // An installed copy whose version can't be read is never compared with anything.
        let unreadable = try Rig()
        unreadable.installed = nil
        await Self.expectCantUpdate(unreadable)
        #expect(unreadable.nothingFetched && unreadable.oldAppIntact)
    }

    @Test func failedVerificationNeverSwaps() async throws {
        let rig = try Rig()
        rig.world.spctl.1 = (3, "/STAGING/BrewxPort.app: rejected\nsource=no usable signature")
        await #expect(throws: SelfUpdateError.notNotarized) { try await rig.replace() }
        #expect(!rig.asked.contains("swap"))
        #expect(rig.oldAppIntact)
        #expect(rig.world.leftovers.isEmpty)
    }

    // MARK: the swap

    @Test func helperSwapFailureKeepsTheOldApp() async throws {
        // Part way: handing the new app to root fails (tests don't run as root), before anything is moved.
        let chownFails = try Rig()
        #expect(getuid() != 0)
        chownFails.swapOwner = 0
        try await Self.expectSwapFailed(chownFails)

        // The rename itself: the Applications folder can't be written to.
        let renameFails = try Rig()
        #expect(chmod(renameFails.applications.path, 0o555) == 0)
        defer { _ = chmod(renameFails.applications.path, 0o755) }
        try await Self.expectSwapFailed(renameFails)

        // The walk: a folder in the new app can't be read, so not all of it could be handed over.
        let walkFails = try Rig()
        let locked = walkFails.world.root.appendingPathComponent("locked-path")
        walkFails.beforeSwap = { staged in
            let folder = staged.appendingPathComponent("Contents/Locked")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? Data().write(to: folder.appendingPathComponent("inside"))
            _ = chmod(folder.path, 0)
            try? Data(folder.path.utf8).write(to: locked)
        }
        do {
            try await walkFails.replace()
            Issue.record("expected the swap to fail")
        } catch {
            guard case .swapFailed = error else { Issue.record("expected .swapFailed, got \(error)"); return }
        }
        #expect(walkFails.oldAppIntact)
        // Let the temporary folder go: as a user, the cleanup can't list what it can't read.
        if let path = try? String(contentsOf: locked, encoding: .utf8) { _ = chmod(path, 0o755) }
    }

    static func expectSwapFailed(_ rig: Rig, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        do {
            try await rig.replace()
            Issue.record("expected the swap to fail", sourceLocation: sourceLocation)
        } catch {
            guard case .swapFailed(let text) = error else {
                Issue.record("expected .swapFailed, got \(error)", sourceLocation: sourceLocation)
                return
            }
            #expect(text.hasPrefix(SelfUpdateError.swapFailedText) && text.count > SelfUpdateError.swapFailedText.count,
                    sourceLocation: sourceLocation)
        }
        // The swap was reached; after it, at most the destination's check right before the exchange.
        let fromSwap = rig.asked.drop { $0 != "swap" }
        #expect(fromSwap.first == "swap", sourceLocation: sourceLocation)
        #expect(fromSwap.dropFirst().allSatisfy { $0 == "owner /Applications/BrewxPort.app" }, "\(rig.asked)",
                sourceLocation: sourceLocation)
        #expect(rig.oldAppIntact, sourceLocation: sourceLocation)
        #expect(rig.world.leftovers.isEmpty, "left \(rig.world.leftovers)", sourceLocation: sourceLocation)
        let names = try FileManager.default.contentsOfDirectory(atPath: rig.applications.path)
        #expect(names == ["BrewxPort.app"], sourceLocation: sourceLocation)
    }

    /// A release zip can carry setuid/setgid bits and ACLs (ditto keeps both as root, and neither codesign nor
    /// Gatekeeper looks at them), and the old app's own permissions could be merged onto the new one. None of it may
    /// reach the root-owned app. Runs as the user: the masking and ACL stripping are the same code as root runs.
    @Test func swapDropsSetuidBitsAndACLs() async throws {
        let rig = try Rig()
        let prepared = SetupFlags()
        // The old app's top folder is wide open; the new one must not inherit that.
        #expect(chmod(rig.app.path, 0o777) == 0)
        prepared.record(Self.addACL("everyone allow add_subdirectory,delete_child", to: rig.app.path))
        rig.beforeSwap = { staged in
            let contents = staged.appendingPathComponent("Contents")
            // setuid plus a write bit: re-applying the mode read before the chown would put setuid back.
            let tool = contents.appendingPathComponent("tool")
            try? Data("x".utf8).write(to: tool)
            prepared.record(chmod(tool.path, 0o4766) == 0)
            // setuid with no write bit at all.
            let quiet = contents.appendingPathComponent("quiet")
            try? Data("x".utf8).write(to: quiet)
            prepared.record(chmod(quiet.path, 0o4755) == 0)
            // setgid and sticky on a folder.
            let shared = contents.appendingPathComponent("Shared")
            try? FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
            prepared.record(chmod(shared.path, 0o3775) == 0)
            prepared.record(Self.addACL("everyone allow add_file,delete_child", to: shared.path))
            // A plain-looking file anyone may write through an ACL.
            let open = contents.appendingPathComponent("open")
            try? Data("x".utf8).write(to: open)
            prepared.record(chmod(open.path, 0o644) == 0)
            prepared.record(Self.addACL("everyone allow write", to: open.path))
            prepared.record(Self.hasACL(open.path))
            prepared.record(Self.addACL("everyone allow write", to: staged.path))
        }
        try await rig.replace()
        #expect(prepared.allTrue, "the test couldn't set up its files")

        let contents = rig.app.appendingPathComponent("Contents")
        #expect(Self.mode(contents.appendingPathComponent("tool")) == 0o744)
        #expect(Self.mode(contents.appendingPathComponent("quiet")) == 0o755)
        #expect(Self.mode(contents.appendingPathComponent("Shared")) == 0o755)
        #expect(Self.mode(contents.appendingPathComponent("open")) == 0o644)
        #expect(Self.mode(rig.app) == 0o755)
        for path in [rig.app, contents.appendingPathComponent("Shared"), contents.appendingPathComponent("open")] {
            #expect(!Self.hasACL(path.path), "\(path.lastPathComponent) kept an ACL")
        }
    }

    /// The real swap checks the destination after it made the staged app safe and before it exchanges anything.
    @Test func swapChecksTheDestinationAfterSecuringAndBeforeTheExchange() throws {
        struct Changed: Error {}
        let rig = try Rig()
        let staged = rig.world.root.appendingPathComponent("staged/BrewxPort.app")
        try Rig.makeApp(at: staged, version: "0.8.4", marker: "new")
        let marker = staged.appendingPathComponent("Contents/marker")
        #expect(chmod(marker.path, 0o666) == 0)
        #expect(throws: Changed.self) {
            try HelperAppReplacer.swapIn(staged, at: rig.app, owner: getuid(), group: getgid(),
                                         beforeExchange: { throw Changed() })
        }
        // Made safe (no group or other write any more), and nothing exchanged.
        #expect(Self.mode(marker) == 0o644)
        #expect(HelperAppReplacer.bundleVersion(staged.path) == "0.8.4")
        #expect(rig.oldAppIntact)
    }

    static func mode(_ url: URL) -> mode_t? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return info.st_mode & 0o7777
    }

    /// `chmod +a` on a test file the user owns.
    static func addACL(_ entry: String, to path: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/chmod")
        process.arguments = ["+a", entry, path]
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// Whether `path` itself (not a link's target) has an extended ACL with at least one entry.
    static func hasACL(_ path: String) -> Bool {
        guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        return acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &entry) == 0
    }

    final class SetupFlags: @unchecked Sendable {
        private let lock = NSLock()
        private var flags: [Bool] = []
        func record(_ ok: Bool) { lock.withLock { flags.append(ok) } }
        var allTrue: Bool { lock.withLock { !flags.isEmpty && !flags.contains(false) } }
    }

    @Test func stoppedRunNeverSwaps() async throws {
        let rig = try Rig()
        let task = Task { () async -> SelfUpdateError? in
            withUnsafeCurrentTask { $0?.cancel() }
            do throws(SelfUpdateError) {
                try await rig.replace()
                return nil
            } catch {
                return error
            }
        }
        let error = await task.value
        guard case .cantUpdate? = error else {
            Issue.record("expected .cantUpdate, got \(String(describing: error))")
            return
        }
        #expect(!rig.asked.contains("swap"))
        #expect(rig.oldAppIntact)
        #expect(rig.world.leftovers.isEmpty)
    }

    // MARK: the test feed

    @Test func testFeedIsOnlyAFileURL() {
        #expect(HelperAppReplacer.feedOverride(from: "file:///Users/Shared/feed/latest.json")
                == URL(fileURLWithPath: "/Users/Shared/feed/latest.json"))
        for value in ["https://example.com/latest.json", "/Users/Shared/feed/latest.json", "", "file"] as [Any] {
            #expect(HelperAppReplacer.feedOverride(from: value) == nil, "\(value)")
        }
        #expect(HelperAppReplacer.feedOverride(from: NSNumber(value: 1)) == nil)
        #expect(HelperAppReplacer.feedOverride(from: nil) == nil)
        #expect(HelperAppReplacer.testFeedKey == "BrewxPortTestUpdateFeed")
    }

    // MARK: who is asking

    @Test func replaceAppArgumentIsPinnedToStrings() {
        let sel = #selector(BrewxPortHelperProtocol.replaceApp(authorization:version:reply:))
        let classes = HelperInterfaces.helper().classes(for: sel, argumentIndex: 1, ofReply: false)
        #expect(classes.count == 1)
        #expect(classes.contains(NSString.self as AnyObject as! AnyHashable))
    }

    /// A real XPC connection to an anonymous listener in this process: the listener reads the client's audit token
    /// the way the helper does, and the token names this process's own code.
    @Test(.timeLimit(.minutes(1))) func clientTokenNamesTheConnectingProcess() async throws {
        let recorder = TokenRecorder()
        let listener = NSXPCListener.anonymous()
        listener.delegate = recorder
        listener.resume()
        defer { listener.invalidate() }
        let client = NSXPCConnection(listenerEndpoint: listener.endpoint)
        client.remoteObjectInterface = HelperInterfaces.helper()
        client.resume()
        defer { client.invalidate() }
        let done = OnceFlag()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let proxy = client.remoteObjectProxyWithErrorHandler { _ in
                if done.claim() { continuation.resume() }
            } as? BrewxPortHelperProtocol
            proxy?.version { _ in if done.claim() { continuation.resume() } }
        }
        let seen = try #require(recorder.seen)
        #expect(seen.pid == getpid())
        let token = try #require(seen.token)
        #expect(token.count == MemoryLayout<audit_token_t>.size)
        let path = try #require(HelperClient.bundlePath(auditToken: token))
        #expect(path == Self.ownCodePath())

        // A token of the right size for a process that isn't there (its pid version changed) names nothing.
        var stale = audit_token_t()
        _ = withUnsafeMutableBytes(of: &stale) { token.copyBytes(to: $0) }
        stale.val.7 &+= 1
        #expect(HelperClient.bundlePath(auditToken: withUnsafeBytes(of: &stale) { Data($0) }) == nil)
        #expect(HelperClient.bundlePath(auditToken: token.prefix(31)) == nil)
        #expect(HelperClient.bundlePath(auditToken: Data()) == nil)
    }

    static func ownCodePath() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var url: CFURL?
        guard SecCodeCopyPath(staticCode, [], &url) == errSecSuccess, let url else { return nil }
        return (url as URL).path
    }

    final class TokenRecorder: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var _seen: (pid: pid_t, token: Data?)?
        var seen: (pid: pid_t, token: Data?)? { lock.withLock { _seen } }

        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            let token = HelperClient.auditToken(of: connection)
            lock.withLock { _seen = (connection.processIdentifier, token) }
            return false
        }
    }

    final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool { lock.withLock { defer { claimed = true }; return !claimed } }
    }

    // MARK: the service's gate (HelperService lives in the helper executable, so its admission step is tested here)

    @Test func refusesUnauthorized() {
        let gate = RunGate()
        // The real authorization check on bytes authd never issued.
        let garbage = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let refusal = HelperAdmission.admit(uid: 501, for: .replaceApp, gate: gate, isAdmin: { _ in true }) {
            do {
                try HelperAuthorization.authorize(externalForm: garbage)
                return nil
            } catch {
                return (error as? HelperError)?.message ?? "\(error)"
            }
        }
        #expect(refusal == HelperError.notAuthorized.message)
        // The refusal let go of the gate: the next request gets in.
        #expect(HelperAdmission.admit(uid: 501, for: .replaceApp, gate: gate, isAdmin: { _ in true }) { nil } == nil)
    }

    @Test func refusesNonAdministratorBeforeAnythingElse() {
        let gate = RunGate()
        let asked = Counter()
        for answer in [false, nil] as [Bool?] {
            let refusal = HelperAdmission.admit(uid: 502, for: .replaceApp, gate: gate, isAdmin: { _ in answer }) {
                asked.bump()
                return nil
            }
            #expect(refusal == "Only an administrator can update BrewxPort.")
        }
        #expect(asked.value == 0)
        #expect(gate.tryEnter())
    }

    @Test func refusesSecondRunWhileOneIsGoing() {
        let gate = RunGate()
        let asked = Counter()
        let authorize: () -> String? = { asked.bump(); return nil }
        #expect(HelperAdmission.admit(uid: 501, for: .replaceApp, gate: gate, isAdmin: { _ in true },
                                      authorize: authorize) == nil)
        let second = HelperAdmission.admit(uid: 501, for: .replaceApp, gate: gate, isAdmin: { _ in true },
                                           authorize: authorize)
        #expect(second == RunGate.busyMessage)
        #expect(asked.value == 1)
        // A runPort or setUpEngine meanwhile shares the same gate.
        #expect(!gate.tryEnter())
        gate.leave()
        #expect(HelperAdmission.admit(uid: 501, for: .replaceApp, gate: gate, isAdmin: { _ in true },
                                      authorize: authorize) == nil)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func bump() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }
}
