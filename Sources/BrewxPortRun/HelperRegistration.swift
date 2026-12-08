import Foundation
import os
import BrewxPortCore
import ServiceManagement
import Synchronization

private let registrationLog = Logger(subsystem: "com.brewxport.app", category: "helper")

public enum HelperState: Equatable, Sendable {
    case notRegistered
    /// Registered, but the user hasn't approved it in System Settings > Login Items yet. Also what a register that
    /// macOS refused with "Operation not permitted" reads as, until a register works.
    case requiresApproval
    case enabled
    /// Enabled, but the running helper is another version from 3 on, which `ensureRegistered` asks to restart onto
    /// the bundled binary.
    case outdated
    case failed(String)
    /// Enabled, but the helper process that answers can't be used and BrewxPort can't replace it: it started from a
    /// program file that's gone (BrewxPort was replaced while it ran, and the app still can't validate it after
    /// waiting for it to make way, ruling R19), or it's from before version 3 and can't be told to restart, or a
    /// restart brought up the same version (ruling R20). Helpers from version 3 on exit by themselves once their file
    /// is gone; an older one runs until BrewxPort is switched off and on in Login Items or the Mac restarts.
    /// Unregistering doesn't help (register then fails), so it's never done on its own nor offered.
    case oldHelperRunning
}

/// `SMAppService.Status` without the ServiceManagement types, so tests need none of them.
public enum DaemonStatus: Sendable, Equatable {
    case notRegistered, enabled, requiresApproval, notFound
    /// A status this build of BrewxPort doesn't know about (a future macOS added one).
    case unknown
}

/// Wraps `SMAppService` for the helper's LaunchDaemon.
public protocol DaemonService: Sendable {
    var status: DaemonStatus { get }
    func register() throws
    func unregister() async throws
    func openSystemSettingsLoginItems()
}

/// Asks the running helper which protocol version it speaks.
public protocol VersionReporting: Sendable {
    func helperVersion() async throws -> Int
    /// Drops any open connection to the helper, so the next call reaches the helper launchd runs now rather than
    /// one that was just unregistered.
    func resetConnection()
}

extension VersionReporting {
    public func resetConnection() {}
}

/// The real service. Never used in tests, and never called on a development Mac.
public struct LiveDaemonService: DaemonService {
    public static let plistName = "com.brewxport.helper.plist"
    public init() {}

    private var service: SMAppService { SMAppService.daemon(plistName: Self.plistName) }

    public var status: DaemonStatus {
        switch service.status {
        case .notRegistered: .notRegistered
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: .notFound
        @unknown default: .unknown
        }
    }
    public func register() throws { try service.register() }
    public func unregister() async throws { try await service.unregister() }
    public func openSystemSettingsLoginItems() { SMAppService.openSystemSettingsLoginItems() }
}

/// Registers the helper and checks that it's the version this app expects.
///
/// `.notFound` maps to `.notRegistered`. On macOS 15, `SMAppService.status` reports `.notFound` for a daemon
/// that has simply never been registered, even when its plist is in the bundle. So `.notFound` can't be
/// trusted to mean "the plist is missing". Registering is the real test.
///
/// `register()` also throws ("Operation not permitted") on the first registration, before the user has approved
/// the helper in Login Items, and the status then becomes `.requiresApproval` (spike
/// `private/spikes/2026-11-helper-authorization.md`). So a throw is followed by a fresh status read, and is only
/// reported as `.failed` when that status isn't `.requiresApproval` or `.enabled`. After an unregister, register can
/// throw the same error while the status stays `.notRegistered` and Login Items shows BrewxPort switched on (VM,
/// 2026-12-06): that reads as `.requiresApproval` too, on every read, until a register works.
///
/// `ensureRegistered()` and `reinstall()` are single flight: a call to either while one of them is in flight awaits
/// that call's result instead of starting another. `refresh()` only reads, and always runs. None of them unregisters
/// on its own; only `reinstall()`, the person's click, does (ruling R20).
public final class HelperRegistration: Sendable {
    static let defaultTimeout: Duration = BrewxPortTimeouts.helperCall
    /// launchd starts a job at most once every 10 seconds, counted from its last start (`ThrottleInterval` in
    /// `man launchd.plist`), and that start may be the version check just before a restart. A retry read after a
    /// restart waits until this long after the restart reply, so it isn't spent against a respawn launchd is still
    /// holding back. (The daemon plist is left alone: changing it could disturb the Login Items approval.)
    static let respawnWait: Duration = .seconds(11)
    /// How long a version call that fails because the helper's signature can't be validated, or because the
    /// connection was dropped, is asked again before the answer stands (ruling R19). A helper that outlived its
    /// program file (version 3 on) refuses the connection and exits within a second, and launchd may hold its
    /// respawn back 10 seconds (`respawnWait`); this covers both with a little to spare. It bounds when the last try
    /// may start, not how long a check takes: each try can take up to `helperCall` (5 seconds) to time out, so one
    /// probe takes at most about `helperCall` + this + `staleHelperRetryPause` + `helperCall`, about 26 seconds.
    /// `ensureRegistered` takes about 31 seconds at most when its first call timed out before the ask again waited, and
    /// about 52 after a restart (the first read, the restart call's two `helperCall`s, the rest of `respawnWait`, then
    /// a probe). It can wait twice: a first probe that waited and then found a helper to restart (`.outdated`) is
    /// followed, after the restart, by a probe that may wait again. That's about 73 seconds at worst, the first probe's
    /// 26 or so in place of the first read.
    static let staleHelperWait: Duration = .seconds(15)
    /// The pause between those tries, each on a fresh connection.
    static let staleHelperRetryPause: Duration = .seconds(1)
    /// A bound on those tries that doesn't depend on the clock moving.
    static let staleHelperMaxTries = 30

    private let service: any DaemonService
    private let connection: any HelperConnecting & VersionReporting
    private let bundledVersion: Int
    private let timeout: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (Duration) async throws -> Void
    /// The registration call in flight, with an id so only that call clears it.
    private let inFlight = Mutex<(id: UUID, task: Task<HelperState, Never>)?>(nil)
    /// The last register was refused with "Operation not permitted" and nothing has worked since: a helper that isn't
    /// registered reads as `.requiresApproval`, not "isn't set up yet".
    private let registerNotPermitted = Mutex(false)
    /// BrewxPort's own update may swap the bundle any moment (`setSelfUpdateUnderway`).
    private let selfUpdateUnderway = Mutex(false)

    public convenience init(service: any DaemonService, connection: any HelperConnecting & VersionReporting) {
        self.init(service: service, connection: connection, bundledVersion: brewxPortHelperVersion,
                  timeout: Self.defaultTimeout)
    }

    init(service: any DaemonService, connection: any HelperConnecting & VersionReporting,
         bundledVersion: Int, timeout: Duration,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.service = service
        self.connection = connection
        self.bundledVersion = bundledVersion
        self.timeout = timeout
        self.now = now
        self.sleep = sleep
    }

    public func refresh() async -> HelperState {
        shown(await probe().state)
    }

    /// What `probe` found, as the person sees it: not registered after a register macOS refused reads as needing
    /// approval. `ensureRegistered` decides on the unmapped state, so it still registers again.
    private func shown(_ state: HelperState) -> HelperState {
        state == .notRegistered && registerNotPermitted.withLock({ $0 }) ? .requiresApproval : state
    }

    /// What one probe found. `fromVersionCall` is true when the state is the version call's answer (not the status's),
    /// so a failure is worth asking again; `waited` is true when the stale-helper wait ran, so the caller doesn't
    /// ask again.
    private struct Probe {
        var state: HelperState
        var fromVersionCall = false
        var waited = false
    }

    /// One version call's outcome.
    private enum Answer {
        case version(Int)
        case timedOut
        case failed(any Error, HelperCallFailure)

        /// A failure that can mean the helper process outlived its program file, or is making way for the new one.
        var startsWait: Bool {
            guard case .failed(_, let failure) = self else { return false }
            return failure == .codeSigning || failure == .connectionLost
        }

        /// Once waiting, a timeout is asked again too: launchd may hold the new helper's start back.
        var keepsWaiting: Bool {
            if case .timedOut = self { return true }
            return startsWait
        }
    }

    /// The status, and for an enabled helper, its version. A version call that fails because the helper's signature
    /// can't be validated, or because the connection was dropped, is asked again on a fresh connection every
    /// `staleHelperRetryPause` for up to `staleHelperWait` (ruling R19): a version 3 helper whose file was replaced
    /// refuses the connection and exits, and launchd starts the new one. A status other than enabled ends the wait
    /// (switching BrewxPort off in Login Items ends the old helper). If the signature still can't be validated after
    /// the wait, the answer is `.oldHelperRunning`. Any other failure, and a timeout with no such failure first,
    /// reads as `.failed` at once, as before. Once BrewxPort's own update is underway, the wait makes no new
    /// connection and the last answer stands (ruling R21). Worst case: see `staleHelperWait`.
    private func probe() async -> Probe {
        let status = service.status
        guard status == .enabled else { return Probe(state: state(for: status)) }
        registerNotPermitted.withLock { $0 = false }
        var answer = await askVersion()
        guard answer.startsWait else { return probe(answer) }
        if case .failed(let error, _) = answer {
            registrationLog.notice("""
                helper version call failed (\(HelperCallFailure.summary(of: error), privacy: .public)); asking again \
                for up to \(Self.staleHelperWait.components.seconds, privacy: .public) s
                """)
        }
        let deadline = now() + Self.staleHelperWait
        var tries = 1
        var stopped = false
        while answer.keepsWaiting, now() < deadline, tries < Self.staleHelperMaxTries {
            try? await sleep(Self.staleHelperRetryPause)
            if selfUpdateIsUnderway {
                stopped = true
                break
            }
            let status = service.status
            guard status == .enabled else { return Probe(state: state(for: status), waited: true) }
            connection.resetConnection()
            answer = await askVersion()
            tries += 1
        }
        var result = probe(answer)
        result.waited = true
        // The case only: a failure's text can carry more than the log needs.
        let outcome = if case .failed = result.state { "failed" } else { String(describing: result.state) }
        let why = stopped ? " (stopped: BrewxPort is updating itself)" : ""
        registrationLog.notice("""
            helper check after \(tries, privacy: .public) tries: \(outcome, privacy: .public)\(why, privacy: .public)
            """)
        return result
    }

    /// The state for any status but `.enabled`, which needs the version call.
    private func state(for status: DaemonStatus) -> HelperState {
        switch status {
        case .notRegistered, .notFound:
            return .notRegistered
        case .unknown:
            return .failed("Unknown helper status")
        case .requiresApproval:
            // Registered after all, so a refused register is behind it.
            registerNotPermitted.withLock { $0 = false }
            return .requiresApproval
        case .enabled:
            return .enabled
        }
    }

    private func probe(_ answer: Answer) -> Probe {
        switch answer {
        case .version(let installed):
            let state: HelperState = switch HelperCompatibility.check(installed: installed, bundled: bundledVersion) {
            case .same: .enabled
            case .restartable: .outdated
            case .incompatible: .oldHelperRunning
            }
            return Probe(state: state, fromVersionCall: true)
        case .timedOut:
            return Probe(state: .failed("The helper didn't answer within \(timeout.components.seconds) seconds."),
                         fromVersionCall: true)
        case .failed(_, .codeSigning):
            return Probe(state: .oldHelperRunning, fromVersionCall: true)
        case .failed(let error, _):
            return Probe(state: .failed("Couldn't ask the helper for its version: \(error.localizedDescription)"),
                         fromVersionCall: true)
        }
    }

    private func askVersion() async -> Answer {
        let connection = self.connection
        do {
            return .version(try await firstResult(within: timeout) { try await connection.helperVersion() })
        } catch is CallTimedOut {
            return .timedOut
        } catch {
            return .failed(error, HelperCallFailure.of(error))
        }
    }

    /// Registers when needed and returns the resulting state. `.requiresApproval` means the caller should show
    /// the "Open Login Items" button.
    ///
    /// It never unregisters (ruling R20): unregistering an approved helper can send it back to Login Items approval,
    /// and after BrewxPort was replaced, registering again then fails with "Operation not permitted" (VM,
    /// 2026-12-06). "Reinstall helper", the person's click, is the only way to that.
    ///
    /// - `.notRegistered` (including `.notFound`): register.
    /// - `.outdated` (another version from 3 on, older or newer than the app): ask it to restart
    ///   (`restartThenRefresh`) so launchd brings up the bundled binary under the same, still approved, registration.
    /// - `.failed` because the version call failed or timed out (a cold on-demand launch, a loaded machine, an XPC
    ///   interruption): drop the connection and ask once more on a fresh one. If that fails too, report `.failed`
    ///   and leave the registration alone; the user can choose "Reinstall helper". When the probe already waited
    ///   for a helper that outlived its program file, that wait was the asking again. An `.unknown` status is
    ///   reported as it is, with "Reinstall helper" offered.
    /// - `.oldHelperRunning` (also a helper from before version 3, which can't restart): report it. Only switching
    ///   BrewxPort off and on in Login Items, or a restart, ends that process.
    ///
    /// Once BrewxPort's own update is underway (`setSelfUpdateUnderway`), it stops after the probe: nothing more may
    /// connect to the helper (ruling R21).
    public func ensureRegistered() async -> HelperState {
        await singleFlight { [self] in await performEnsureRegistered() }
    }

    private func performEnsureRegistered() async -> HelperState {
        let probe = await probe()
        guard !selfUpdateIsUnderway else { return shown(probe.state) }
        switch probe.state {
        case .notRegistered:
            return await registerThenRefresh()
        case .outdated:
            return await restartThenRefresh()
        case .failed:
            guard probe.fromVersionCall, !probe.waited else { return probe.state }
            connection.resetConnection()
            return await refresh()
        case .requiresApproval, .enabled, .oldHelperRunning:
            return probe.state
        }
    }

    /// Unregisters (errors ignored: a broken registration may not unregister cleanly, and registering again is
    /// still the way out), registers, and reads the status again. The app calls this only when the user clicks
    /// "Reinstall helper", never on its own for a helper that didn't answer.
    public func reinstall() async -> HelperState {
        await singleFlight { [self] in await performReinstall() }
    }

    private func performReinstall() async -> HelperState {
        try? await service.unregister()
        connection.resetConnection()
        return await registerThenRefresh()
    }

    /// Restarting keeps the Login Items approval that unregistering can cost. A restarted helper that still answers
    /// with a version other than the bundled one (launchd started the same binary) reads as `.oldHelperRunning`, never
    /// re-registered (ruling R20). The helper that answers after a restart is a cold start: the first read goes at
    /// once, and one that doesn't answer in time is asked once more on a fresh connection, no sooner than
    /// `respawnWait` after the restart reply, unless that read already waited for the helper (`staleHelperWait`
    /// outlasts the throttle) or BrewxPort's own update started meanwhile (ruling R21). A helper
    /// that turned the restart down is busy with a root run, so it's left alone and reported.
    private func restartThenRefresh() async -> HelperState {
        guard await connection.restartHelper() else {
            return .failed("BrewxPort's helper couldn't restart into the new version. It may be busy with another "
                           + "run. Try again in a moment.")
        }
        // `restartHelper` returns after the reply (and after the old helper went), so this is no earlier than it.
        let restarted = now()
        connection.resetConnection()
        var after = await probe()
        // A probe that already waited for the helper outlasted launchd's throttle: asking again would wait twice.
        if case .failed = after.state, !after.waited {
            let left = restarted + Self.respawnWait - now()
            if left > .zero { try? await sleep(left) }
            guard !selfUpdateIsUnderway else { return shown(after.state) }
            connection.resetConnection()
            after = await probe()
        }
        let state = shown(after.state)
        return state == .outdated ? .oldHelperRunning : state
    }

    public func openLoginItems() { service.openSystemSettingsLoginItems() }

    /// The app sets this when a run with BrewxPort's own update launches, and clears it when that run ends without
    /// a swap. While it's set, a check that's waiting on the helper makes no new connection and returns what it last
    /// read: the bundle may be swapped any moment, and the helper would then validate this process against a bundle
    /// that's gone (ruling R21). The person's Update never waits for that check.
    public func setSelfUpdateUnderway(_ underway: Bool) {
        selfUpdateUnderway.withLock { $0 = underway }
        if underway { registrationLog.notice("BrewxPort's own update is underway: no new helper connections") }
    }

    private var selfUpdateIsUnderway: Bool { selfUpdateUnderway.withLock { $0 } }

    /// Joins the registration call in flight, or starts `work` as the new one. The task is created under the lock,
    /// so two callers can't both start one, and it clears itself (by id) when it ends.
    private func singleFlight(_ work: @escaping @Sendable () async -> HelperState) async -> HelperState {
        let task = inFlight.withLock { current -> Task<HelperState, Never> in
            if let current { return current.task }
            let id = UUID()
            let task = Task { [self] in
                let state = await work()
                inFlight.withLock { if $0?.id == id { $0 = nil } }
                return state
            }
            current = (id, task)
            return task
        }
        return await task.value
    }

    /// Registers, drops any connection to the helper that ran before, and reads the status again. A throw from
    /// `register()` is reported as `.failed` only when the status afterwards isn't `.requiresApproval` or
    /// `.enabled`; "Operation not permitted" reads as `.requiresApproval` whatever the status (`shown`).
    private func registerThenRefresh() async -> HelperState {
        var registerError: (any Error)?
        do { try service.register() } catch { registerError = error }
        let notPermitted = registerError.map(Self.isNotPermitted) ?? false
        registerNotPermitted.withLock { $0 = notPermitted }
        if let registerError {
            registrationLog.error("""
                register failed (\(HelperCallFailure.summary(of: registerError), privacy: .public)); \
                read as needing approval: \(notPermitted, privacy: .public)
                """)
        }
        connection.resetConnection()
        let after = await refresh()
        guard let registerError else { return after }
        switch after {
        case .requiresApproval, .enabled: return after
        default: return .failed("Couldn't register the helper: \(registerError.localizedDescription)")
        }
    }

    /// SMAppService's "Operation not permitted": POSIX EPERM, or the same code in its own error domain (the VM notes
    /// say "error 1" without the domain; the log line above records it).
    static func isNotPermitted(_ error: any Error) -> Bool {
        let error = error as NSError
        return error.code == Int(EPERM)
            && (error.domain == NSPOSIXErrorDomain || error.domain == SMAppServiceErrorDomain)
    }
}
