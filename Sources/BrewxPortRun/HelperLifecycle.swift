import Foundation
import Synchronization

/// When BrewxPortHelper ends itself because its own program file was replaced (ruling R19).
///
/// The helper is an on-demand LaunchDaemon that otherwise never exits, so it outlives a BrewxPort replaced under it:
/// by hand, by Finder, by BrewxPort's own update, or by its own `replaceApp`. The app's connection can't validate a
/// process whose file is gone (errSecCSNoSuchCode) and drops every reply, so the helper looked broken until the Mac
/// restarted (VM, 2026-12-06). So on every new connection the helper stats the path it started from. Once that file is
/// missing or is another file, it refuses the connection and exits as soon as no call is in flight, and launchd
/// starts the new binary on the next connection, under the same registration and approval. A file-system watch on the
/// executable wouldn't do: a Finder replace renames only the bundle folder.
///
/// It lives here, not in the helper executable, so the decision is tested without root: the stat and the exit timer
/// are seams.
public final class HelperLifecycle: Sendable {
    /// Which file a path names: `st_dev` and `st_ino`. A new BrewxPort is a new file even at the same path.
    public struct FileIdentity: Equatable, Sendable {
        public let device: Int32
        public let inode: UInt64
        public init(device: Int32, inode: UInt64) {
            self.device = device
            self.inode = inode
        }
    }

    /// Why a connection was refused. The raw value is what the helper's log says.
    public enum Reason: String, Equatable, Sendable {
        case missing = "its program file is gone"
        case replaced = "its program file was replaced"
        case leaving = "it's exiting because its program file changed"
    }

    public enum Verdict: Equatable, Sendable {
        case accept
        case refuse(Reason)
    }

    /// How long after the last call ends the helper exits: the same short delay as `restart`, so a reply sent just
    /// before is out first.
    public static let exitDelay: Duration = .milliseconds(500)
    /// The refusal a new run gets on a connection that was already open while the helper waits to exit. It never
    /// starts new work then, or a stream of calls could keep the old process alive.
    public static let leavingMessage = "BrewxPort's helper is restarting. Try again in a moment."

    /// The identity of the file at a path, or nil when there's none (`identity(of:)` in the helper).
    public typealias Identify = @Sendable (String) -> FileIdentity?
    /// Runs the closure after the delay (the main queue in the helper).
    public typealias Schedule = @Sendable (Duration, @escaping @Sendable () -> Void) -> Void

    private struct State {
        var inFlight = 0
        var leaving = false
    }

    private let executable: String?
    private let original: FileIdentity?
    private let identify: Identify
    private let schedule: Schedule
    private let exit: @Sendable () -> Void
    private let state = Mutex(State())

    /// `executable` is the helper's own full path (`ownExecutablePath()`); its identity is read now, at start.
    public init(executable: String?, identify: @escaping Identify = HelperLifecycle.identity(of:),
                schedule: @escaping Schedule, exit: @escaping @Sendable () -> Void) {
        self.executable = executable
        self.original = executable.flatMap(identify)
        self.identify = identify
        self.schedule = schedule
        self.exit = exit
    }

    /// False when the program file couldn't be read at start: then nothing can be compared, and every connection is
    /// accepted as before.
    public var watchesProgramFile: Bool { original != nil }

    /// On every new connection, and after `replaceApp` swapped the bundle: is the program file still the one this
    /// process started from? When it isn't, the helper leaves: this and every later connection is refused, and it
    /// exits `exitDelay` after the last call in flight ends (at once when there's none).
    public func check() -> Verdict {
        guard let executable, let original else { return .accept }
        if state.withLock({ $0.leaving }) { return .refuse(.leaving) }
        let now = identify(executable)
        if now == original { return .accept }
        let reason: Reason = now == nil ? .missing : .replaced
        let idle = state.withLock { s -> Bool in
            s.leaving = true
            return s.inFlight == 0
        }
        if idle { scheduleExit() }
        return .refuse(reason)
    }

    /// A call that does work (a `port` run, a setup, `replaceApp`) holds the exit back until `callEnded()`, whichever
    /// connection it came on. False while the helper is leaving: the call must be refused with `leavingMessage`.
    public func callBegan() -> Bool {
        state.withLock { s in
            guard !s.leaving else { return false }
            s.inFlight += 1
            return true
        }
    }

    /// After the call's reply has gone out.
    public func callEnded() {
        let idleAndLeaving = state.withLock { s -> Bool in
            s.inFlight = max(0, s.inFlight - 1)
            return s.leaving && s.inFlight == 0
        }
        if idleAndLeaving { scheduleExit() }
    }

    /// Checked again when the timer fires, so a call that somehow began meanwhile still holds the exit back.
    private func scheduleExit() {
        schedule(Self.exitDelay) { [self] in
            let go = state.withLock { $0.leaving && $0.inFlight == 0 }
            if go { exit() }
        }
    }

    // MARK: the live seams

    /// `stat` (following links, as exec did) of `path`; nil when nothing is there.
    public static func identity(of path: String) -> FileIdentity? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return FileIdentity(device: info.st_dev, inode: info.st_ino)
    }

    /// The kernel's full path of this process's executable (`proc_pidpath`). launchd gives the helper a relative
    /// `argv[0]` (`Contents/Library/HelperTools/BrewxPortHelper`), which can't be stat'ed from the helper's
    /// working directory.
    public static func ownExecutablePath() -> String? {
        // PROC_PIDPATHINFO_MAXSIZE is 4 * MAXPATHLEN; the macro doesn't import into Swift.
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(getpid(), &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
    }
}
