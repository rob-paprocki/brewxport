import Testing
import Foundation
import BrewxPortCore
import BrewxPortRun
@testable import BrewxPortUI

/// The installer's swap and cleanup on real temp folders, and the relaunch's command line (never spawned).
@Suite struct SelfUpdateInstallerTests {
    final class World: @unchecked Sendable {
        let root: URL
        let bundle: URL
        let staging: URL
        var prepareError: SelfUpdateError?
        var recheckError: SelfUpdateError?
        var breakStaged = false
        private let lock = NSLock()
        private var _rechecks: [(URL, String)] = []
        /// Every staged app `recheck` was asked about, with the version it was to be.
        var rechecks: [(URL, String)] { lock.withLock { _rechecks } }

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("installer-\(UUID().uuidString)")
            bundle = root.appendingPathComponent("Applications/BrewxPort.app")
            staging = root.appendingPathComponent("staging")
            try Self.makeApp(at: bundle, marker: "old")
        }

        deinit {
            // An unreadable folder blocks removal.
            Self.makeReadable(root)
            try? FileManager.default.removeItem(at: root)
        }

        static func makeApp(at app: URL, marker: String) throws {
            let contents = app.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            try Data(marker.utf8).write(to: contents.appendingPathComponent("marker"))
        }

        static func makeReadable(_ folder: URL) {
            guard let walker = FileManager.default.enumerator(atPath: folder.path) else { return }
            chmod(folder.path, 0o755)
            for case let name as String in walker { chmod(folder.appendingPathComponent(name).path, 0o755) }
        }

        var marker: String? {
            (try? String(contentsOf: bundle.appendingPathComponent("Contents/marker"), encoding: .utf8))
        }

        var offer: SelfUpdateOffer {
            SelfUpdateOffer(
                version: "0.9.0",
                zip: ReleaseAsset(name: "BrewxPort-0.9.0.zip", url: URL(string: "https://example.invalid/z.zip")!,
                                  sha256: String(repeating: "a", count: 64), size: 10),
                releasePage: URL(string: "https://example.invalid/r")!)
        }

        func installer(swap: @escaping SelfUpdateInstaller.Swap = SelfUpdateInstaller.swapAsUser)
            -> SelfUpdateInstaller {
            SelfUpdateInstaller(bundle: bundle, running: "0.8.3", prepare: { _, _, _ throws(SelfUpdateError) in
                if let error = self.prepareError { throw error }
                let work = self.staging.appendingPathComponent(UUID().uuidString)
                let app = work.appendingPathComponent("unpacked/BrewxPort.app")
                try? Self.makeApp(at: app, marker: "new")
                // Setuid, group/other write and a folder nobody can read: what a tampered zip could carry.
                let tool = app.appendingPathComponent("Contents/tool")
                try? Data("x".utf8).write(to: tool)
                chmod(tool.path, 0o6777)
                if self.breakStaged {
                    let locked = app.appendingPathComponent("Contents/locked")
                    try? FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
                    chmod(locked.path, 0o000)
                }
                return app
            }, recheck: { app, version throws(SelfUpdateError) in
                self.lock.withLock { self._rechecks.append((app, version)) }
                if let error = self.recheckError { throw error }
            }, swap: swap)
        }

        var stagingLeftovers: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? [])
        }
    }

    @Test func installsVerifiedAppInPlace() async throws {
        let world = try World()
        let box = LockedLines()
        try await world.installer().install(world.offer, log: { box.add($0) })
        let lines = box.lines
        #expect(world.marker == "new")
        #expect(lines.last == "BrewxPort 0.9.0 is installed.")
        // The work folder is gone, and the staged tool lost setuid and group/other write on the way in.
        #expect(world.stagingLeftovers.isEmpty)
        var info = stat()
        #expect(stat(world.bundle.appendingPathComponent("Contents/tool").path, &info) == 0)
        #expect(info.st_mode & 0o7022 == 0)
        // No backup of the old app is left beside it.
        let beside = try FileManager.default.contentsOfDirectory(atPath: world.bundle.deletingLastPathComponent().path)
        #expect(beside == ["BrewxPort.app"])
    }

    @Test func failedSwapKeepsTheOldApp() async throws {
        let world = try World()
        world.breakStaged = true
        do {
            try await world.installer().install(world.offer, log: { _ in })
            Issue.record("the swap should have failed")
        } catch {
            guard case .swapFailed(let text) = error else { Issue.record("wrong error \(error)"); return }
            #expect(text.hasPrefix(SelfUpdateError.swapFailedText))
        }
        #expect(world.marker == "old")
        // The work folder goes even when the swap fails.
        World.makeReadable(world.staging)
        #expect(world.stagingLeftovers.count <= 1)
    }

    /// Ruling R23: `replaceItemAt` can throw after it has exchanged the two apps. The step reports a failed swap, so
    /// its words mustn't promise the old copy is still there: here the new one is.
    @Test func swapThatThrowsAfterTheExchangeLeavesTheNewApp() async throws {
        struct AfterTheExchange: Error {}
        let world = try World()
        do {
            try await world.installer(swap: { destination, staged in
                try SelfUpdateInstaller.swapAsUser(destination, staged)
                throw AfterTheExchange()
            }).install(world.offer, log: { _ in })
            Issue.record("the swap should have failed")
        } catch {
            guard case .swapFailed(let text) = error else { Issue.record("wrong error \(error)"); return }
            #expect(text.hasPrefix(SelfUpdateError.swapFailedText))
            #expect(!text.contains("your copy is unchanged"))
        }
        #expect(world.marker == "new")
        #expect(world.stagingLeftovers.isEmpty)
    }

    @Test func failedVerificationTouchesNothing() async throws {
        let world = try World()
        world.prepareError = .notNotarized
        await #expect(throws: SelfUpdateError.notNotarized) {
            try await world.installer().install(world.offer, log: { _ in })
        }
        #expect(world.marker == "old")
        #expect(!FileManager.default.fileExists(atPath: world.staging.path))
    }

    // MARK: Ruling R16: an automatic update is prepared ahead, then swapped in

    @Test func preparedUpdateWaitsThenSwapsIn() async throws {
        let world = try World()
        let installer = world.installer()
        let staged = try await installer.prepare(world.offer, log: { _ in })
        // Downloaded and verified, nothing replaced.
        #expect(staged.version == "0.9.0")
        #expect(staged.app.lastPathComponent == "BrewxPort.app")
        #expect(staged.workFolder.deletingLastPathComponent().path == world.staging.path)
        #expect(world.marker == "old")
        #expect(world.stagingLeftovers.count == 1)
        #expect(world.rechecks.isEmpty)
        // The swap checks the staged copy again, puts it in place, and its work folder goes.
        let box = LockedLines()
        try await installer.swap(staged, log: { box.add($0) })
        #expect(world.rechecks.map(\.0) == [staged.app])
        #expect(world.rechecks.map(\.1) == ["0.9.0"])
        #expect(world.marker == "new")
        #expect(box.lines.last == "BrewxPort 0.9.0 is installed.")
        #expect(world.stagingLeftovers.isEmpty)
        // The person's one-go install doesn't check twice what it has just checked.
        let again = try World()
        try await again.installer().install(again.offer, log: { _ in })
        #expect(again.rechecks.isEmpty)
        #expect(again.marker == "new")
    }

    @Test func stagedCopyThatChangedIsNeverSwappedIn() async throws {
        let world = try World()
        let installer = world.installer()
        let staged = try await installer.prepare(world.offer, log: { _ in })
        world.recheckError = .signature("changed")
        await #expect(throws: SelfUpdateError.signature("changed")) {
            try await installer.swap(staged, log: { _ in })
        }
        #expect(world.marker == "old")
        #expect(world.stagingLeftovers.isEmpty)
        // A swap that fails keeps the old app, and the staged copy goes too.
        let broken = try World()
        broken.breakStaged = true
        let brokenInstaller = broken.installer()
        let brokenStaged = try await brokenInstaller.prepare(broken.offer, log: { _ in })
        await #expect(throws: (any Error).self) { try await brokenInstaller.swap(brokenStaged, log: { _ in }) }
        #expect(broken.marker == "old")
        World.makeReadable(broken.staging)
        #expect(broken.stagingLeftovers.count <= 1)
    }

    @Test func discardAndLaunchClearStaging() async throws {
        let world = try World()
        let installer = world.installer()
        let staged = try await installer.prepare(world.offer, log: { _ in })
        let kept = try await installer.prepare(world.offer, log: { _ in })
        installer.discard(staged)
        #expect(world.stagingLeftovers == [kept.workFolder.lastPathComponent])
        #expect(world.marker == "old")
        // At launch nothing is being prepared, so whatever an earlier launch left goes.
        SelfUpdateInstaller.clearStaging(world.staging)
        #expect(!FileManager.default.fileExists(atPath: world.staging.path))
        #expect(world.marker == "old")
    }

    @Test func relaunchCommandArguments() {
        let app = URL(fileURLWithPath: "/Applications/Brew Xport $(x).app")
        let quiet = Relauncher.arguments(pid: 4242, app: app, openWindow: false)
        #expect(quiet == [
            "sh", "-c", Relauncher.script,
            "sh", "4242", "/Applications/Brew Xport $(x).app", "--after-update",
            "/usr/bin/open", "/usr/bin/pgrep", "/bin/sleep", "/usr/bin/logger", "/usr/bin/id"])
        let window = Relauncher.arguments(pid: 7, app: app, openWindow: true)
        #expect(window[6] == "--after-update-window")
        // Nothing but the fixed script is shell text.
        #expect(!window[2].contains("Brew Xport") && !window[2].contains("4242") && !window[2].contains("7;"))
        #expect(!window[2].contains("/usr/bin/") && !window[2].contains("/bin/sleep"))
    }

    /// The real script run by /bin/sh against stub tools in a temp folder; nothing real is launched.
    final class RelaunchRig {
        let folder: URL
        let app = "/Applications/Brew Xport $(x).app"

        /// `survivesOn`: the open (1, 2, 3) after which a BrewxPort stays running; nil if none does.
        init(survivesOn: Int?, runningAtStart: Bool = false) throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("relaunch-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let dir = folder.path
            try stub("open", """
                echo "$*" >> "\(dir)/opens"
                n=$(wc -l < "\(dir)/opens" | tr -d ' ')
                [ "$n" = "\(survivesOn ?? 0)" ] && echo up > "\(dir)/running"
                exit 0
                """)
            try stub("pgrep", "echo \"$*\" >> \"\(dir)/pgreps\"; [ -f \"\(dir)/running\" ]")
            try stub("sleep", "echo \"$1\" >> \"\(dir)/sleeps\"")
            try stub("logger", "echo \"$*\" >> \"\(dir)/log\"")
            try stub("id", "echo 501")
            if runningAtStart { try "up".write(to: folder.appendingPathComponent("running"), atomically: true, encoding: .utf8) }
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        private func stub(_ name: String, _ body: String) throws {
            let url = folder.appendingPathComponent(name)
            try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        func lines(_ name: String) -> [String] {
            let text = (try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)) ?? ""
            return text.split(separator: "\n").map(String.init)
        }

        /// Runs the script with a pid that has already exited; returns its exit status.
        func run(openWindow: Bool = false) throws -> Int32 {
            let dead = Process()
            dead.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            try dead.run()
            dead.waitUntilExit()
            var tools = Relauncher.Tools()
            tools.open = folder.appendingPathComponent("open").path
            tools.pgrep = folder.appendingPathComponent("pgrep").path
            tools.sleep = folder.appendingPathComponent("sleep").path
            tools.logger = folder.appendingPathComponent("logger").path
            tools.id = folder.appendingPathComponent("id").path
            let argv = Relauncher.arguments(pid: dead.processIdentifier, app: URL(fileURLWithPath: app),
                                            openWindow: openWindow, tools: tools)
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = Array(argv.dropFirst())
            try shell.run()
            shell.waitUntilExit()
            return shell.terminationStatus
        }
    }

    @Test func relaunchStopsWhenTheFirstLaunchSurvives() throws {
        let rig = try RelaunchRig(survivesOn: 1)
        #expect(try rig.run() == 0)
        #expect(rig.lines("opens") == ["-a \(rig.app) --args --after-update"])
        #expect(rig.lines("log").contains("-t brewxport-relaunch opening (attempt 1)"))
        #expect(rig.lines("log").contains("-t brewxport-relaunch running after attempt 1"))
        // By name and user, never by path.
        #expect(rig.lines("pgreps").allSatisfy { $0 == "-U 501 -x BrewxPort" })
    }

    @Test func relaunchRetriesAfterAKilledLaunch() throws {
        let rig = try RelaunchRig(survivesOn: 2)
        #expect(try rig.run() == 0)
        #expect(rig.lines("opens").count == 2)
        #expect(rig.lines("log").contains("-t brewxport-relaunch not running after attempt 1"))
        #expect(rig.lines("log").contains("-t brewxport-relaunch running after attempt 2"))
        #expect(rig.lines("sleeps") == ["1", "3", "6"])
    }

    @Test func relaunchGivesUpAfterThreeOpens() throws {
        let rig = try RelaunchRig(survivesOn: nil)
        #expect(try rig.run() == 1)
        #expect(rig.lines("opens").count == 3)
        #expect(rig.lines("sleeps") == ["1", "3", "6", "9"])
        #expect(rig.lines("log").last == "-t brewxport-relaunch gave up after 3 attempts")
    }

    @Test func relaunchNeverOpensACopyThatIsAlreadyRunning() throws {
        let rig = try RelaunchRig(survivesOn: nil, runningAtStart: true)
        #expect(try rig.run() == 0)
        #expect(rig.lines("opens").isEmpty)
    }

    @Test func relaunchDoesNotRetryWhenACopyAppearsBetweenAttempts() throws {
        // The first open's launch dies, but the person (or a login item) starts one during the wait.
        let rig = try RelaunchRig(survivesOn: nil)
        let sleep = rig.folder.appendingPathComponent("sleep")
        try "#!/bin/sh\necho \"$1\" >> \"\(rig.folder.path)/sleeps\"\n[ \"$1\" = 3 ] && echo up > \"\(rig.folder.path)/running\"\nexit 0\n"
            .write(to: sleep, atomically: true, encoding: .utf8)
        #expect(try rig.run() == 0)
        #expect(rig.lines("opens").count == 1)
    }

    @Test func relaunchCarriesTheFlagToOpen() throws {
        let quiet = try RelaunchRig(survivesOn: 1)
        _ = try quiet.run(openWindow: false)
        #expect(quiet.lines("opens").first?.hasSuffix("--args --after-update") == true)
        let window = try RelaunchRig(survivesOn: 1)
        _ = try window.run(openWindow: true)
        #expect(window.lines("opens").first?.hasSuffix("--args --after-update-window") == true)
    }

    @MainActor @Test func fallbackOpensANewCopyWithTheSameFlag() {
        // A second copy, not the running one brought forward, told the same as the relaunch would tell it.
        let quiet = Relauncher.fallbackConfiguration(openWindow: false)
        #expect(quiet.createsNewApplicationInstance)
        #expect(quiet.arguments == [LaunchMode.afterUpdateFlag])
        let window = Relauncher.fallbackConfiguration(openWindow: true)
        #expect(window.createsNewApplicationInstance)
        #expect(window.arguments == [LaunchMode.afterUpdateWindowFlag])
    }
}

final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func add(_ line: String) { lock.withLock { storage.append(line) } }
    var lines: [String] { lock.withLock { storage } }
}
