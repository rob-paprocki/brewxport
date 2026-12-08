import AppKit
import Foundation

/// Starts BrewxPort again once this copy has quit.
public protocol Relaunching: Sendable {
    /// Spawns a detached helper that waits for this process to exit, then opens `app`. The caller terminates the
    /// app itself, straight after.
    func relaunch(app: URL, openWindow: Bool) throws
    /// The fallback when `relaunch` can't start: opens a second copy of `app` at once, told the same as `relaunch`
    /// would tell it. The caller terminates this copy straight after, so the old code never runs on from a bundle
    /// the update replaced.
    @MainActor func openNewInstance(app: URL, openWindow: Bool) async throws
}

/// The live relauncher: a small shell loop in its own session, so it outlives BrewxPort.
public struct Relauncher: Relaunching {
    /// The detached shell script. Waits for the old pid to exit, pauses 1 s (the first launch of a freshly swapped bundle can lose a race with
    /// Gatekeeper's scan), then opens the app and checks that a BrewxPort is running for this user, up to 3 opens in
    /// all, waiting 3 s, 6 s and 9 s after them. It never opens a copy that's already running, because a second
    /// `open` would send a reopen event and show the window during a quiet restart.
    /// Positional arguments: 1 pid, 2 app, 3 flag, 4 open, 5 pgrep, 6 sleep, 7 logger, 8 id; named first because a
    /// shell function has its own `$1`.
    static let script = """
        pid=$1 app=$2 flag=$3 open=$4 pgrep=$5 sleep=$6 logger=$7 id=$8
        while /bin/kill -0 "$pid" 2>/dev/null; do "$sleep" 0.2; done
        uid=$("$id" -u)
        log() { "$logger" -t brewxport-relaunch "$1"; }
        running() { "$pgrep" -U "$uid" -x BrewxPort >/dev/null 2>&1; }
        "$sleep" 1
        n=1
        while [ "$n" -le 3 ]; do
            if running; then log "already running before attempt $n"; exit 0; fi
            log "opening (attempt $n)"
            "$open" -a "$app" --args "$flag"
            "$sleep" $((n * 3))
            if running; then log "running after attempt $n"; exit 0; fi
            log "not running after attempt $n"
            n=$((n + 1))
        done
        log "gave up after 3 attempts"
        exit 1
        """

    private let processID: Int32

    public init(processID: Int32 = ProcessInfo.processInfo.processIdentifier) { self.processID = processID }

    /// The tools the script runs, by full path; tests pass stubs.
    struct Tools: Equatable {
        var open = "/usr/bin/open"
        var pgrep = "/usr/bin/pgrep"
        var sleep = "/bin/sleep"
        var logger = "/usr/bin/logger"
        var id = "/usr/bin/id"
    }

    /// The shell's argv. The pid, app path, flag and tool paths are positional arguments, never part of the script
    /// text.
    static func arguments(pid: Int32, app: URL, openWindow: Bool, tools: Tools = Tools()) -> [String] {
        let flag = openWindow ? LaunchMode.afterUpdateWindowFlag : LaunchMode.afterUpdateFlag
        return ["sh", "-c", script, "sh", String(pid), app.path, flag,
                tools.open, tools.pgrep, tools.sleep, tools.logger, tools.id]
    }

    public func relaunch(app: URL, openWindow: Bool) throws {
        let argv = Self.arguments(pid: processID, app: app, openWindow: openWindow)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd in 0...2 {
            posix_spawn_file_actions_addopen(&actions, Int32(fd), "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0)
        }
        var cArgs = argv.map { strdup($0) } + [nil]
        defer { cArgs.forEach { free($0) } }
        var pid: pid_t = 0
        let code = posix_spawn(&pid, "/bin/sh", &actions, &attributes, &cArgs, environ)
        guard code == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                          userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))])
        }
    }

    @MainActor public func openNewInstance(app: URL, openWindow: Bool) async throws {
        let configuration = Self.fallbackConfiguration(openWindow: openWindow)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NSWorkspace.shared.openApplication(at: app, configuration: configuration) { _, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    /// A new instance, because without it macOS would only bring this running copy forward; and the relaunch's own
    /// flag, so the new copy knows it was updated and whether to show its window.
    @MainActor static func fallbackConfiguration(openWindow: Bool) -> NSWorkspace.OpenConfiguration {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = [openWindow ? LaunchMode.afterUpdateWindowFlag : LaunchMode.afterUpdateFlag]
        return configuration
    }
}
