import Foundation
import Synchronization
import Testing
@testable import BrewxPortRun

/// The helper's own program file as a scripted identity, and its exit timer as a list the test fires by hand.
private final class Scene: Sendable {
    static let path = "/Applications/BrewxPort.app/Contents/Library/HelperTools/BrewxPortHelper"
    static let original = HelperLifecycle.FileIdentity(device: 1, inode: 100)

    /// What a stat of the program file finds now; nil when it's gone.
    let file = Mutex<HelperLifecycle.FileIdentity?>(Scene.original)
    let statted = Mutex<[String]>([])
    let timers = Mutex<[(delay: Duration, fire: @Sendable () -> Void)]>([])
    let exits = Mutex(0)

    func lifecycle(executable: String? = Scene.path) -> HelperLifecycle {
        HelperLifecycle(
            executable: executable,
            identify: { path in
                self.statted.withLock { $0.append(path) }
                return self.file.withLock { $0 }
            },
            schedule: { delay, fire in self.timers.withLock { $0.append((delay, fire)) } },
            exit: { self.exits.withLock { $0 += 1 } })
    }

    var delays: [Duration] { timers.withLock { $0.map(\.delay) } }
    var exitCount: Int { exits.withLock { $0 } }

    /// Runs every timer set so far, as the main queue would once the delay has passed.
    func fireTimers() {
        let due = timers.withLock { timers in
            defer { timers = [] }
            return timers
        }
        for timer in due { timer.fire() }
    }
}

@Suite struct HelperLifecycleTests {
    @Test func sameFileAcceptsAndStays() {
        let scene = Scene()
        let lifecycle = scene.lifecycle()
        #expect(lifecycle.watchesProgramFile)
        #expect(lifecycle.check() == .accept)
        #expect(lifecycle.check() == .accept)
        #expect(lifecycle.callBegan())
        lifecycle.callEnded()
        scene.fireTimers()
        #expect(scene.delays.isEmpty)
        #expect(scene.exitCount == 0)
        // Every check stats the full path it started from, never launchd's relative argv[0].
        #expect(scene.statted.withLock { Set($0) } == [Scene.path])
        #expect(scene.statted.withLock { $0.count } == 3)
    }

    @Test func missingFileRefusesAndExitsOnceIdle() {
        let scene = Scene()
        let lifecycle = scene.lifecycle()
        scene.file.withLock { $0 = nil }
        #expect(lifecycle.check() == .refuse(.missing))
        #expect(scene.delays == [HelperLifecycle.exitDelay])
        #expect(scene.exitCount == 0)
        scene.fireTimers()
        #expect(scene.exitCount == 1)
    }

    @Test func differentInodeRefusesAndExitsOnceIdle() {
        let scene = Scene()
        let lifecycle = scene.lifecycle()
        scene.file.withLock { $0 = HelperLifecycle.FileIdentity(device: 1, inode: 101) }
        #expect(lifecycle.check() == .refuse(.replaced))
        // Later connections are refused without another stat, and the exit is set once.
        #expect(lifecycle.check() == .refuse(.leaving))
        #expect(scene.statted.withLock { $0.count } == 2)
        #expect(scene.delays == [HelperLifecycle.exitDelay])
        scene.fireTimers()
        #expect(scene.exitCount == 1)
    }

    @Test func sameInodeOnAnotherVolumeIsAnotherFile() {
        let scene = Scene()
        let lifecycle = scene.lifecycle()
        scene.file.withLock { $0 = HelperLifecycle.FileIdentity(device: 2, inode: 100) }
        #expect(lifecycle.check() == .refuse(.replaced))
    }

    /// A `port` run, a setup or `replaceApp` from another connection is never cut off: the exit waits until it ends,
    /// and no new call starts meanwhile.
    @Test func callInFlightOnAnotherConnectionDelaysTheExit() {
        let scene = Scene()
        let lifecycle = scene.lifecycle()
        #expect(lifecycle.callBegan())
        #expect(lifecycle.callBegan())
        scene.file.withLock { $0 = HelperLifecycle.FileIdentity(device: 1, inode: 101) }
        #expect(lifecycle.check() == .refuse(.replaced))
        #expect(scene.delays.isEmpty)
        #expect(!lifecycle.callBegan())
        lifecycle.callEnded()
        scene.fireTimers()
        #expect(scene.delays.isEmpty)
        #expect(scene.exitCount == 0)
        lifecycle.callEnded()
        #expect(scene.delays == [HelperLifecycle.exitDelay])
        scene.fireTimers()
        #expect(scene.exitCount == 1)
    }

    /// `replaceApp` swaps the bundle the helper runs from: checked after the swap, the helper leaves once the reply
    /// is out (the call ends after its reply).
    @Test func afterReplaceAppTheHelperLeavesOnceTheReplyIsOut() {
        let scene = Scene()
        let lifecycle = scene.lifecycle()
        #expect(lifecycle.callBegan())
        scene.file.withLock { $0 = HelperLifecycle.FileIdentity(device: 1, inode: 207) }
        #expect(lifecycle.check() == .refuse(.replaced))
        #expect(scene.delays.isEmpty)
        lifecycle.callEnded()
        scene.fireTimers()
        #expect(scene.exitCount == 1)
    }

    /// A program file that couldn't be read at start can't be compared: connections are accepted as before.
    @Test func unreadableAtStartAcceptsAsBefore() {
        let scene = Scene()
        scene.file.withLock { $0 = nil }
        let lifecycle = scene.lifecycle()
        #expect(!lifecycle.watchesProgramFile)
        #expect(lifecycle.check() == .accept)
        let unnamed = Scene().lifecycle(executable: nil)
        #expect(!unnamed.watchesProgramFile)
        #expect(unnamed.check() == .accept)
        #expect(scene.delays.isEmpty)
    }

    @Test func liveIdentityFollowsTheFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lifecycle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("BrewxPortHelper")
        try Data("old".utf8).write(to: file)
        let first = HelperLifecycle.identity(of: file.path)
        #expect(first != nil)
        #expect(HelperLifecycle.identity(of: file.path) == first)
        // A swap renames a new file over the old one.
        let staged = folder.appendingPathComponent("staged")
        try Data("new".utf8).write(to: staged)
        #expect(rename(staged.path, file.path) == 0)
        #expect(HelperLifecycle.identity(of: file.path) != first)
        try FileManager.default.removeItem(at: file)
        #expect(HelperLifecycle.identity(of: file.path) == nil)
        // The kernel's path for this process: absolute, and a file that's there.
        let own = HelperLifecycle.ownExecutablePath()
        #expect(own?.hasPrefix("/") == true)
        #expect(own.flatMap(HelperLifecycle.identity(of:)) != nil)
    }

    @Test func leavingMessageIsPlain() {
        #expect(!HelperLifecycle.leavingMessage.isEmpty)
        #expect(!HelperLifecycle.leavingMessage.contains("—"))
    }
}
