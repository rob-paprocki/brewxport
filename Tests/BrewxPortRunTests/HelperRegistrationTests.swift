import Foundation
import BrewxPortCore
import Synchronization
import Testing
@testable import BrewxPortRun

private final class FakeService: DaemonService {
    private let state: Mutex<(status: DaemonStatus, calls: [String])>
    /// Status after register() succeeds.
    let statusAfterRegister: DaemonStatus
    /// When set, register() throws it (after recording the call).
    let registerError: (any Error)?
    /// The status after register() throws; nil leaves it unchanged.
    let statusAfterThrow: DaemonStatus?
    /// When set, unregister() throws it (after recording the call and changing nothing).
    let unregisterError: (any Error)?
    /// How long register() blocks before the status changes, so concurrent callers overlap.
    let registerDelay: TimeInterval
    /// Runs when register() succeeds: launchd now has the bundled helper binary.
    let onRegister: (@Sendable () -> Void)?
    /// How many register() calls throw `registerError`; the ones after that succeed.
    private let throwsLeft: Mutex<Int>
    init(_ status: DaemonStatus, afterRegister: DaemonStatus = .enabled, registerError: (any Error)? = nil,
         afterThrow: DaemonStatus? = nil, unregisterError: (any Error)? = nil, registerDelay: TimeInterval = 0,
         registerThrows: Int = .max, onRegister: (@Sendable () -> Void)? = nil) {
        state = Mutex((status, []))
        self.registerDelay = registerDelay
        self.onRegister = onRegister
        statusAfterRegister = afterRegister
        self.registerError = registerError
        statusAfterThrow = afterThrow
        self.unregisterError = unregisterError
        throwsLeft = Mutex(registerThrows)
    }
    var calls: [String] { state.withLock { $0.calls } }
    var status: DaemonStatus { state.withLock { $0.status } }
    /// What System Settings changes behind the app's back (a switch in Login Items).
    func set(_ status: DaemonStatus) { state.withLock { $0.status = status } }
    func register() throws {
        let after = statusAfterRegister
        state.withLock { $0.calls.append("register") }
        if registerDelay > 0 { Thread.sleep(forTimeInterval: registerDelay) }
        let throwsNow = throwsLeft.withLock { left -> Bool in
            guard left > 0 else { return false }
            left -= 1
            return true
        }
        if let registerError, throwsNow {
            if let statusAfterThrow { state.withLock { $0.status = statusAfterThrow } }
            throw registerError
        }
        state.withLock { $0.status = after }
        onRegister?()
    }
    func unregister() async throws {
        state.withLock { $0.calls.append("unregister") }
        if let unregisterError { throw unregisterError }
        state.withLock { $0.status = .notRegistered }
    }
    func openSystemSettingsLoginItems() { state.withLock { $0.calls.append("open") } }
}

private final class FakeConnection: HelperConnecting, VersionReporting {
    /// `neverUntilReset(v)`: never answers on the first connection; answers `v` once the connection was reset.
    /// `xpc(error, times:, then:)`: the first `times` calls fail with the XPC `error`; the ones after answer `then`.
    enum Mode: Sendable { case version(Int), fail, never, neverUntilReset(Int), xpc(NSError, times: Int, then: Int) }
    let mode: Mode
    /// What `restartHelper()` answers (false: the helper was busy and didn't restart).
    let restartReply: Bool
    /// The version a restarted helper answers; nil means restarting changed nothing.
    let versionAfterRestart: Int?
    let asked = Mutex(0)
    let resets = Mutex(0)
    let restarts = Mutex(0)
    /// Version calls after a restart that fail before one answers (a cold start).
    let failuresAfterRestart: Mutex<Int>
    /// What those calls throw; nil throws `HelperError.notAuthorized`.
    let errorAfterRestart: NSError?
    /// Set once the service registered the bundled helper: the version it answers from then on.
    let registered = Mutex<Int?>(nil)
    /// Every call in order, so tests can check what happened before what.
    let events = Mutex<[String]>([])
    /// How many calls an `xpc` mode has failed so far.
    let xpcFailures = Mutex(0)
    /// Told about each event as it's recorded (a test clock marks the time).
    let onEvent: (@Sendable (String) -> Void)?
    init(_ mode: Mode, restartReply: Bool = true, versionAfterRestart: Int? = nil, failuresAfterRestart: Int = 0,
         errorAfterRestart: NSError? = nil, onEvent: (@Sendable (String) -> Void)? = nil) {
        self.mode = mode
        self.restartReply = restartReply
        self.versionAfterRestart = versionAfterRestart
        self.failuresAfterRestart = Mutex(failuresAfterRestart)
        self.errorAfterRestart = errorAfterRestart
        self.onEvent = onEvent
    }
    private func note(_ event: String) {
        events.withLock { $0.append(event) }
        onEvent?(event)
    }
    func resetConnection() {
        resets.withLock { $0 += 1 }
        note("reset")
    }
    func helperVersion() async throws -> Int {
        asked.withLock { $0 += 1 }
        if let v = registered.withLock({ $0 }) {
            note("version \(v)")
            return v
        }
        if restarts.withLock({ $0 }) > 0 {
            let fail = failuresAfterRestart.withLock { left -> Bool in
                guard left > 0 else { return false }
                left -= 1
                return true
            }
            if fail {
                note("version failed")
                if let errorAfterRestart { throw errorAfterRestart }
                throw HelperError.notAuthorized
            }
            if let v = versionAfterRestart {
                note("version \(v)")
                return v
            }
        }
        switch mode {
        case .version(let v):
            note("version \(v)")
            return v
        case .fail: throw HelperError.notAuthorized
        case .xpc(let error, let times, let then):
            let fails = xpcFailures.withLock { failed -> Bool in
                guard failed < times else { return false }
                failed += 1
                return true
            }
            guard fails else {
                note("version \(then)")
                return then
            }
            note("version failed")
            throw error
        case .neverUntilReset(let v) where resets.withLock({ $0 }) > 0: return v
        case .never, .neverUntilReset:
            // Never replies, and ignores cancellation on purpose.
            await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
            return 0
        }
    }
    func restartHelper() async -> Bool {
        restarts.withLock { $0 += 1 }
        note("restart")
        return restartReply
    }
    func authorize(_ secret: SecretBuffer) async throws -> Data { Data() }
    func runPort(authorization: Data, arguments: [String],
                 onOutput: @escaping @Sendable (OutputEvent) -> Void) async throws -> Int32 { 0 }
    func setUpEngine(authorization: Data, target: SetupTarget,
                     onOutput: @escaping @Sendable (OutputEvent) -> Void) async throws -> Int32 { 0 }
    func replaceApp(version: String, authorization: Data,
                    onOutput: @escaping @Sendable (OutputEvent) -> Void) async throws -> (Int32, String?) { (0, nil) }
    func endAuthorization() async {}
}

/// Time that only moves when a test moves it or something sleeps on it. Records each sleep, and the time of each
/// event it's told about.
private final class TestClock: Sendable {
    private let base = ContinuousClock.now
    private let state = Mutex<(elapsed: Duration, sleeps: [Duration], marks: [(String, Duration)])>((.zero, [], []))

    var sleeps: [Duration] { state.withLock { $0.sleeps } }
    var marks: [(String, Duration)] { state.withLock { $0.marks } }
    func now() -> ContinuousClock.Instant { base + state.withLock { $0.elapsed } }
    func advance(by duration: Duration) { state.withLock { $0.elapsed += duration } }
    func sleep(_ duration: Duration) async throws {
        state.withLock {
            $0.sleeps.append(duration)
            $0.elapsed += duration
        }
    }
    func mark(_ event: String) {
        state.withLock { s in
            let elapsed = s.elapsed
            s.marks.append((event, elapsed))
        }
    }
    /// When `event` was first recorded.
    func time(of event: String) -> Duration? { marks.first { $0.0 == event }?.1 }

    func registration(_ service: any DaemonService, _ connection: any HelperConnecting & VersionReporting,
                      bundledVersion: Int, timeout: Duration = HelperRegistration.defaultTimeout)
        -> HelperRegistration {
        HelperRegistration(service: service, connection: connection, bundledVersion: bundledVersion,
                           timeout: timeout, now: { self.now() }, sleep: { try await self.sleep($0) })
    }

    /// All the time slept, added up.
    var slept: Duration { sleeps.reduce(.zero, +) }
}

/// A value set after the closure that reads it was made.
private final class Later<Value: Sendable>: Sendable {
    let value = Mutex<Value?>(nil)
}

@Suite struct HelperRegistrationTests {
    @Test func unapprovedHelperReportsRequiresApproval() async throws {
        let service = FakeService(.requiresApproval)
        let connection = FakeConnection(.version(brewxPortHelperVersion))
        let registration = HelperRegistration(service: service, connection: connection)
        #expect(await registration.refresh() == .requiresApproval)
        #expect(connection.asked.withLock { $0 } == 0)
        #expect(await registration.ensureRegistered() == .requiresApproval)
        #expect(service.calls.isEmpty)
        registration.openLoginItems()
        #expect(service.calls == ["open"])
    }

    /// A helper from before version 3 can't be told to restart, and BrewxPort never re-registers on its own (ruling
    /// R20; the VM showed unregister then register ending in "Operation not permitted"). It reads as an older copy
    /// still running, whether read or ensured, every time, and the registration is left alone.
    @Test func helperBeforeVersion3IsOldHelperRunning() async {
        for installed in [2, 1] {
            let service = FakeService(.enabled)
            let connection = FakeConnection(.version(installed))
            let registration = HelperRegistration(service: service, connection: connection)
            #expect(await registration.refresh() == .oldHelperRunning, "\(installed)")
            #expect(await registration.ensureRegistered() == .oldHelperRunning)
            #expect(await registration.ensureRegistered() == .oldHelperRunning)
            #expect(service.calls.isEmpty)
            #expect(connection.restarts.withLock { $0 } == 0)
        }
    }

    @Test func matchingVersionIsEnabled() async throws {
        let service = FakeService(.enabled)
        let registration = HelperRegistration(service: service, connection: FakeConnection(.version(brewxPortHelperVersion)))
        #expect(await registration.ensureRegistered() == .enabled)
        #expect(service.calls.isEmpty)
    }

    @Test func notRegisteredRegisters() async throws {
        let service = FakeService(.notRegistered)
        let registration = HelperRegistration(service: service, connection: FakeConnection(.version(brewxPortHelperVersion)))
        #expect(await registration.ensureRegistered() == .enabled)
        #expect(service.calls == ["register"])
        let needs = FakeService(.notRegistered, afterRegister: .requiresApproval)
        let r2 = HelperRegistration(service: needs, connection: FakeConnection(.fail))
        #expect(await r2.ensureRegistered() == .requiresApproval)
    }

    @Test func notFoundMeansNotRegistered() async {
        let registration = HelperRegistration(service: FakeService(.notFound), connection: FakeConnection(.fail))
        #expect(await registration.refresh() == .notRegistered)
    }

    @Test func unknownStatusIsFailed() async {
        let registration = HelperRegistration(service: FakeService(.unknown), connection: FakeConnection(.fail))
        #expect(await registration.refresh() == .failed("Unknown helper status"))
    }

    @Test func notFoundRegistersThenRefreshes() async throws {
        let service = FakeService(.notFound, afterRegister: .requiresApproval)
        let registration = HelperRegistration(service: service, connection: FakeConnection(.fail))
        #expect(await registration.ensureRegistered() == .requiresApproval)
        #expect(service.calls == ["register"])
    }

    @Test func registerFailureReportsFailed() async throws {
        struct Boom: LocalizedError { var errorDescription: String? { "plist missing" } }
        let service = FakeService(.notFound, registerError: Boom())
        let registration = HelperRegistration(service: service, connection: FakeConnection(.fail))
        let state = await registration.ensureRegistered()
        guard case .failed(let message) = state else { Issue.record("expected .failed, got \(state)"); return }
        #expect(message.contains("plist missing"))
        #expect(service.calls == ["register"])
    }

    /// First launch (spike: before approval, register() throws "Operation not permitted" and the status becomes
    /// requiresApproval). The window must offer "Open Login Items", not report a failure.
    @Test func firstLaunchRegisterThrowsThenRequiresApproval() async {
        let eperm = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM),
                            userInfo: [NSLocalizedDescriptionKey: "Operation not permitted"])
        let service = FakeService(.notFound, registerError: eperm, afterThrow: .requiresApproval)
        let registration = HelperRegistration(service: service, connection: FakeConnection(.fail))
        #expect(await registration.ensureRegistered() == .requiresApproval)
        #expect(service.calls == ["register"])
    }

    @Test func registerThrowsButHelperIsEnabledReportsEnabled() async {
        struct Boom: Error {}
        let service = FakeService(.notRegistered, registerError: Boom(), afterThrow: .enabled)
        let registration = HelperRegistration(service: service, connection: FakeConnection(.version(brewxPortHelperVersion)))
        #expect(await registration.ensureRegistered() == .enabled)
    }

    /// A status this build doesn't know reads as `.failed` and is left alone (ruling R20): Reinstall helper is
    /// offered, and only the person's click runs it.
    @Test func unknownStatusIsLeftForThePerson() async {
        let service = FakeService(.unknown, afterRegister: .enabled)
        let connection = FakeConnection(.version(brewxPortHelperVersion))
        let registration = HelperRegistration(service: service, connection: connection)
        #expect(await registration.ensureRegistered() == .failed("Unknown helper status"))
        #expect(service.calls.isEmpty)
        #expect(connection.asked.withLock { $0 } == 0)
        #expect(HelperStateDisplay.offersReinstall(.failed("Unknown helper status")))
        #expect(await registration.reinstall() == .enabled)
        #expect(service.calls == ["unregister", "register"])
    }

    @Test func reinstallRegistersEvenWhenUnregisterThrows() async {
        struct Stuck: Error {}
        let service = FakeService(.unknown, afterRegister: .requiresApproval, unregisterError: Stuck())
        let registration = HelperRegistration(service: service, connection: FakeConnection(.fail))
        #expect(await registration.reinstall() == .requiresApproval)
        #expect(service.calls == ["unregister", "register"])
    }

    @Test(.timeLimit(.minutes(1))) func timeoutThenFreshConnectionSucceedsWithoutUnregister() async {
        // A cold launch: the first version call times out, the retry on a fresh connection answers.
        let service = FakeService(.enabled)
        let connection = FakeConnection(.neverUntilReset(brewxPortHelperVersion))
        // The retry's answer has to beat its own fresh timer, so give it 1 s: a loaded CI runner has delayed
        // in-process work by up to 1.65 s, and 200 ms only won by queue order.
        let registration = HelperRegistration(service: service, connection: connection,
                                              bundledVersion: brewxPortHelperVersion, timeout: .seconds(1))
        #expect(await registration.ensureRegistered() == .enabled)
        #expect(service.calls.isEmpty)
        #expect(connection.resets.withLock { $0 } == 1)
        #expect(connection.asked.withLock { $0 } == 2)
    }

    @Test func failedStaysFailedWithoutUnregister() async {
        // Enabled and approved, but the helper won't answer even on a fresh connection: report it, don't touch it.
        let service = FakeService(.enabled)
        let connection = FakeConnection(.fail)
        let registration = HelperRegistration(service: service, connection: connection)
        guard case .failed = await registration.ensureRegistered() else { Issue.record("expected .failed"); return }
        #expect(service.calls.isEmpty)
        #expect(service.status == .enabled)
        #expect(connection.asked.withLock { $0 } == 2)
        #expect(HelperStateDisplay.offersReinstall(.failed("x")))
        #expect(!HelperStateDisplay.offersReinstall(.enabled))
        #expect(!HelperStateDisplay.offersReinstall(nil))
    }

    @Test func reinstallUnregistersAndRegisters() async {
        let service = FakeService(.enabled, afterRegister: .enabled)
        let connection = FakeConnection(.version(brewxPortHelperVersion))
        let registration = HelperRegistration(service: service, connection: connection)
        #expect(await registration.reinstall() == .enabled)
        #expect(service.calls == ["unregister", "register"])
        #expect(connection.resets.withLock { $0 } == 2)
    }

    @Test func versionErrorIsFailed() async {
        let registration = HelperRegistration(service: FakeService(.enabled), connection: FakeConnection(.fail))
        guard case .failed = await registration.refresh() else { Issue.record("expected .failed"); return }
    }

    @Test(.timeLimit(.minutes(1))) func versionCallTimesOut() async {
        // The production timeout is pinned here, and a short one is timed below, so the test doesn't wait 5 s.
        #expect(HelperRegistration.defaultTimeout == BrewxPortTimeouts.helperCall)
        let registration = HelperRegistration(service: FakeService(.enabled), connection: FakeConnection(.never),
                                              bundledVersion: brewxPortHelperVersion, timeout: .milliseconds(200))
        let start = ContinuousClock.now
        let state = await registration.refresh()
        let elapsed = ContinuousClock.now - start
        guard case .failed = state else { Issue.record("expected .failed, got \(state)"); return }
        // Guards against waiting for a call that never answers (a hang, cut off at the 60 s time limit); CI took
        // up to 2.3 s for the same 200 ms firstResult timeout.
        #expect(elapsed < .seconds(11))
    }

    @Test func concurrentEnsureRegisteredRegistersOnce() async {
        let service = FakeService(.notRegistered, registerDelay: 0.2)
        let connection = FakeConnection(.version(brewxPortHelperVersion))
        let registration = HelperRegistration(service: service, connection: connection)
        async let first = registration.ensureRegistered()
        async let second = registration.ensureRegistered()
        let (a, b) = await (first, second)
        #expect(service.calls == ["register"])
        #expect(a == .enabled)
        #expect(a == b)
    }

    // MARK: version 3 on: restart instead of unregistering

    @Test func compatibilityVerdicts() {
        #expect(HelperCompatibility.check(installed: 3, bundled: 3) == .same)
        #expect(HelperCompatibility.check(installed: 7, bundled: 7) == .same)
        #expect(HelperCompatibility.check(installed: 3, bundled: 4) == .restartable)
        #expect(HelperCompatibility.check(installed: 3, bundled: 9) == .restartable)
        #expect(HelperCompatibility.check(installed: 5, bundled: 6) == .restartable)
        // A version 2 helper doesn't know the restart request.
        #expect(HelperCompatibility.check(installed: 2, bundled: 3) == .incompatible)
        #expect(HelperCompatibility.check(installed: 2, bundled: 4) == .incompatible)
        #expect(HelperCompatibility.check(installed: 1, bundled: 3) == .incompatible)
        #expect(HelperCompatibility.check(installed: 0, bundled: 3) == .incompatible)
        #expect(HelperCompatibility.check(installed: -1, bundled: 3) == .incompatible)
        // A helper newer than the app (an older app opened after a newer one) knows it too, from version 3 on.
        #expect(HelperCompatibility.check(installed: 4, bundled: 3) == .restartable)
        #expect(HelperCompatibility.check(installed: 9, bundled: 4) == .restartable)
        #expect(HelperCompatibility.check(installed: 2, bundled: 1) == .incompatible)
    }

    /// The first self-updating release meets the version 2 helper still running (its old bundle survived, say in
    /// the Trash, so it still answers): it can't be told to restart and isn't re-registered (ruling R20). The person
    /// switches BrewxPort off and on in Login Items, and the next check finds the bundled helper.
    @Test func v2HelperIsLeftForLoginItems() async {
        let connection = FakeConnection(.version(2))
        let service = FakeService(.enabled)
        let registration = HelperRegistration(service: service, connection: connection)
        #expect(await registration.ensureRegistered() == .oldHelperRunning)
        #expect(service.calls.isEmpty)
        #expect(connection.restarts.withLock { $0 } == 0)
        connection.registered.withLock { $0 = brewxPortHelperVersion }
        #expect(await registration.ensureRegistered() == .enabled)
        #expect(service.calls.isEmpty)
    }

    /// A later release meets a version 3 helper: it restarts onto the bundled binary and is never unregistered, so
    /// its Login Items approval stays. The connection is dropped after the restart, before the version is asked.
    @Test func v3HelperRestartsInsteadOfUnregistering() async {
        let connection = FakeConnection(.version(3), versionAfterRestart: 4)
        let service = FakeService(.enabled)
        let registration = HelperRegistration(service: service, connection: connection, bundledVersion: 4,
                                              timeout: HelperRegistration.defaultTimeout)
        #expect(await registration.refresh() == .outdated)
        #expect(await registration.ensureRegistered() == .enabled)
        #expect(service.calls.isEmpty)
        #expect(service.status == .enabled)
        #expect(connection.restarts.withLock { $0 } == 1)
        #expect(connection.events.withLock { $0 } == ["version 3", "version 3", "restart", "reset", "version 4"])
    }

    /// The restarted helper is a cold start: one that doesn't answer in time is asked once more on a fresh
    /// connection, never unregistered for it.
    @Test func restartedHelperSlowToAnswerIsAskedAgainNotUnregistered() async {
        let clock = TestClock()
        let connection = FakeConnection(.version(3), versionAfterRestart: 4, failuresAfterRestart: 1)
        let service = FakeService(.enabled)
        let registration = clock.registration(service, connection, bundledVersion: 4)
        #expect(await registration.ensureRegistered() == .enabled)
        #expect(service.calls.isEmpty)
        #expect(connection.events.withLock { $0 }
                == ["version 3", "restart", "reset", "version failed", "reset", "version 4"])
    }

    /// launchd starts a job at most once every 10 seconds, and the helper's last start may be the version check
    /// just before the restart. So the first read after the restart goes at once, and the retry waits until 11
    /// seconds after the restart reply: only for what's left of them, and not at all once they've passed.
    @Test func restartRetryWaitsOutLaunchdsRespawnThrottle() async {
        // The first read after the restart fails after its 5 second timeout (simulated on the test clock).
        let clock = TestClock()
        let connection = FakeConnection(.version(3), versionAfterRestart: 4, failuresAfterRestart: 1) { event in
            clock.mark(event)
            if event == "version failed" { clock.advance(by: HelperRegistration.defaultTimeout) }
        }
        let registration = clock.registration(FakeService(.enabled), connection, bundledVersion: 4)
        #expect(HelperRegistration.respawnWait == .seconds(11))
        #expect(await registration.ensureRegistered() == .enabled)
        let restarted = clock.time(of: "restart")
        #expect(restarted != nil)
        #expect(clock.time(of: "version failed") == restarted)
        #expect(clock.sleeps == [.seconds(6)])
        if let restarted, let retried = clock.time(of: "version 4") {
            #expect(retried - restarted >= .seconds(11))
        } else {
            Issue.record("no retry read: \(clock.marks)")
        }

        // A first read that already took longer than the throttle: the retry goes straight away.
        let late = TestClock()
        let slow = FakeConnection(.version(3), versionAfterRestart: 4, failuresAfterRestart: 1) { event in
            if event == "version failed" { late.advance(by: .seconds(12)) }
        }
        #expect(await late.registration(FakeService(.enabled), slow, bundledVersion: 4).ensureRegistered() == .enabled)
        #expect(late.sleeps.isEmpty)

        // A read that answers at once never waits.
        let quick = TestClock()
        let fresh = FakeConnection(.version(3), versionAfterRestart: 4)
        #expect(await quick.registration(FakeService(.enabled), fresh, bundledVersion: 4).ensureRegistered()
                == .enabled)
        #expect(quick.sleeps.isEmpty)
    }

    /// The helper restarted but still answers with its old version (launchd started the same binary): it reads as
    /// an older copy still running, with no re-registering (ruling R20).
    @Test func restartThatDoesntHelpIsOldHelperRunning() async {
        let connection = FakeConnection(.version(3))
        let service = FakeService(.enabled)
        let registration = HelperRegistration(service: service, connection: connection, bundledVersion: 4,
                                              timeout: HelperRegistration.defaultTimeout)
        #expect(await registration.ensureRegistered() == .oldHelperRunning)
        #expect(service.calls.isEmpty)
        #expect(connection.restarts.withLock { $0 } == 1)
    }

    /// A restarted helper whose connection keeps dropping is waited out once (that wait outlasts launchd's respawn
    /// throttle), never a second time in the same call, and never unregistered.
    @Test func restartedHelperThatKeepsDroppingIsWaitedOutOnce() async {
        let clock = TestClock()
        let connection = FakeConnection(.version(3), failuresAfterRestart: .max, errorAfterRestart: Self.invalidated)
        let service = FakeService(.enabled)
        let state = await clock.registration(service, connection, bundledVersion: 4).ensureRegistered()
        guard case .failed = state else { Issue.record("expected .failed, got \(state)"); return }
        #expect(service.calls.isEmpty)
        #expect(connection.restarts.withLock { $0 } == 1)
        #expect(clock.slept >= .seconds(14) && clock.slept <= HelperRegistration.staleHelperWait)
    }

    /// The helper turned the restart down because a root run is going: unregistering would cut that run short, so
    /// it's left registered and reported; the next check asks again.
    @Test func busyHelperThatWontRestartIsLeftAlone() async {
        let connection = FakeConnection(.version(3), restartReply: false)
        let service = FakeService(.enabled)
        let registration = HelperRegistration(service: service, connection: connection, bundledVersion: 4,
                                              timeout: HelperRegistration.defaultTimeout)
        let state = await registration.ensureRegistered()
        guard case .failed(let message) = state else { Issue.record("expected .failed, got \(state)"); return }
        // It shows on the Helper page and in the run panel, which has no Check again.
        #expect(message.contains("Try again in a moment."))
        #expect(!message.contains("Check again"))
        #expect(!message.contains("—"))
        #expect(service.calls.isEmpty)
        #expect(connection.restarts.withLock { $0 } == 1)
    }

    /// A helper newer than the app (an older BrewxPort opened after a newer one) is asked to restart from version 3
    /// on, never re-registered (ruling R20); one from before version 3 reads as an older copy running.
    @Test func newerHelperThanAppIsRestartedNotReregistered() async {
        let connection = FakeConnection(.version(4), versionAfterRestart: 3)
        let service = FakeService(.enabled)
        let registration = HelperRegistration(service: service, connection: connection, bundledVersion: 3,
                                              timeout: HelperRegistration.defaultTimeout)
        #expect(await registration.refresh() == .outdated)
        #expect(await registration.ensureRegistered() == .enabled)
        #expect(service.calls.isEmpty)
        #expect(connection.restarts.withLock { $0 } == 1)

        let old = FakeConnection(.version(2))
        let oldService = FakeService(.enabled)
        #expect(await HelperRegistration(service: oldService, connection: old, bundledVersion: 1,
                                         timeout: HelperRegistration.defaultTimeout).ensureRegistered()
                == .oldHelperRunning)
        #expect(oldService.calls.isEmpty)
        #expect(old.restarts.withLock { $0 } == 0)
    }

    /// Ruling R20 as one sweep: whatever an enabled helper's check finds, `ensureRegistered` never unregisters.
    @Test(.timeLimit(.minutes(1))) func ensureNeverUnregisters() async {
        let clock = TestClock()
        let cases: [(String, DaemonStatus, FakeConnection, Int)] = [
            ("v1", .enabled, FakeConnection(.version(1)), 3),
            ("v2", .enabled, FakeConnection(.version(2)), 3),
            ("newer v4", .enabled, FakeConnection(.version(4)), 3),
            ("unknown status", .unknown, FakeConnection(.version(3)), 3),
            ("code signing", .enabled, FakeConnection(.xpc(Self.codeSigning, times: .max, then: 0)), 3),
            ("connection lost", .enabled, FakeConnection(.xpc(Self.invalidated, times: .max, then: 0)), 3),
            ("version call fails", .enabled, FakeConnection(.fail), 3),
            ("restart refused", .enabled, FakeConnection(.version(3), restartReply: false), 4),
            ("restart still outdated", .enabled, FakeConnection(.version(3)), 4),
        ]
        for (name, status, connection, bundled) in cases {
            let service = FakeService(status)
            let state = await clock.registration(service, connection, bundledVersion: bundled).ensureRegistered()
            #expect(!service.calls.contains("unregister"), "\(name): \(state)")
            #expect(service.status == status, "\(name)")
        }
    }

    // MARK: a helper that outlived its program file (ruling R19)

    static let codeSigning = NSError(domain: NSCocoaErrorDomain, code: NSXPCConnectionCodeSigningRequirementFailure)
    static let invalidated = NSError(domain: NSCocoaErrorDomain, code: NSXPCConnectionInvalid)

    /// BrewxPort was replaced while its helper ran, and that helper (version 3 on) ends itself: the app asks again on
    /// a fresh connection until launchd's new binary answers, and never re-registers for it.
    @Test func codeSigningFailureThatClearsIsEnabledWithoutReinstall() async {
        let clock = TestClock()
        let connection = FakeConnection(.xpc(Self.codeSigning, times: 3, then: brewxPortHelperVersion))
        let service = FakeService(.enabled)
        let registration = clock.registration(service, connection, bundledVersion: brewxPortHelperVersion)
        #expect(await registration.ensureRegistered() == .enabled)
        #expect(service.calls.isEmpty)
        #expect(connection.restarts.withLock { $0 } == 0)
        #expect(connection.events.withLock { $0 } == ["version failed", "reset", "version failed", "reset",
                                                       "version failed", "reset", "version 3"])
        #expect(clock.slept <= HelperRegistration.staleHelperWait)
    }

    /// A version 3 helper on its way out refuses the connection, which the app sees as invalidated: it's asked
    /// again the same way.
    @Test func invalidatedConnectionIsRetriedTheSameWay() async {
        let clock = TestClock()
        let connection = FakeConnection(.xpc(Self.invalidated, times: 2, then: brewxPortHelperVersion))
        let service = FakeService(.enabled)
        #expect(await clock.registration(service, connection, bundledVersion: brewxPortHelperVersion).refresh()
                == .enabled)
        #expect(service.calls.isEmpty)
        #expect(connection.asked.withLock { $0 } == 3)
    }

    /// A helper from before version 3 never exits by itself. After about 15 seconds (launchd may hold a respawn back
    /// 10), the app says an older copy is still running and leaves the registration alone: no reinstall, no
    /// unregister, and never a second wait in the same call.
    @Test func codeSigningFailureThatPersistsIsOldHelperRunning() async {
        let clock = TestClock()
        let connection = FakeConnection(.xpc(Self.codeSigning, times: .max, then: 0))
        let service = FakeService(.enabled)
        let registration = clock.registration(service, connection, bundledVersion: brewxPortHelperVersion)
        #expect(HelperRegistration.staleHelperWait == .seconds(15))
        #expect(await registration.ensureRegistered() == .oldHelperRunning)
        #expect(service.calls.isEmpty)
        #expect(service.status == .enabled)
        #expect(connection.restarts.withLock { $0 } == 0)
        #expect(clock.slept >= .seconds(14) && clock.slept <= HelperRegistration.staleHelperWait)
        #expect(connection.resets.withLock { $0 } == connection.asked.withLock { $0 } - 1)
        // Reading again (coming back to the app) and Check again (an ensure) say the same, and still touch nothing.
        #expect(await registration.refresh() == .oldHelperRunning)
        #expect(await registration.ensureRegistered() == .oldHelperRunning)
        #expect(service.calls.isEmpty)
        #expect(HelperStateDisplay.offersLoginItems(.oldHelperRunning))
        #expect(!HelperStateDisplay.offersReinstall(.oldHelperRunning))
    }

    /// A connection that keeps dropping is waited out the same way, once, then reads as `.failed` (its signature was
    /// never refused, so it isn't an older copy) and is left alone: no unregister, no second wait.
    @Test func connectionLostThatPersistsIsFailedAfterOneWait() async {
        let clock = TestClock()
        let connection = FakeConnection(.xpc(Self.invalidated, times: .max, then: 0))
        let service = FakeService(.enabled)
        let registration = clock.registration(service, connection, bundledVersion: brewxPortHelperVersion)
        let state = await registration.ensureRegistered()
        guard case .failed(let message) = state else { Issue.record("expected .failed, got \(state)"); return }
        #expect(message.hasPrefix("Couldn't ask the helper for its version"))
        #expect(service.calls.isEmpty)
        #expect(service.status == .enabled)
        #expect(clock.slept >= .seconds(14) && clock.slept <= HelperRegistration.staleHelperWait)
        #expect(connection.resets.withLock { $0 } == connection.asked.withLock { $0 } - 1)
        #expect(HelperStateDisplay.offersReinstall(state))
    }

    /// BrewxPort's own update is about to swap the bundle (ruling R21): a check in its wait makes no new connection
    /// from then on and returns what it last read, and nothing follows it (no restart, no register). Once the update
    /// is over without a swap, checks connect again.
    @Test func waitStopsOnceSelfUpdateIsUnderway() async {
        let clock = TestClock()
        let later = Later<HelperRegistration>()
        let connection = FakeConnection(.xpc(Self.codeSigning, times: .max, then: 0)) { event in
            clock.mark(event)
            if clock.marks.filter({ $0.0 == "version failed" }).count == 3 {
                later.value.withLock { $0 }?.setSelfUpdateUnderway(true)
            }
        }
        let service = FakeService(.enabled)
        let registration = clock.registration(service, connection, bundledVersion: brewxPortHelperVersion)
        later.value.withLock { $0 = registration }
        #expect(await registration.ensureRegistered() == .oldHelperRunning)
        #expect(connection.asked.withLock { $0 } == 3)
        #expect(connection.resets.withLock { $0 } == 2)
        #expect(service.calls.isEmpty)
        #expect(clock.slept <= .seconds(3))

        // A restart's retry, after its wait, doesn't connect either.
        let restarting = FakeConnection(.version(3), versionAfterRestart: 4, failuresAfterRestart: 1) { event in
            if event == "version failed" { later.value.withLock { $0 }?.setSelfUpdateUnderway(true) }
        }
        let second = clock.registration(FakeService(.enabled), restarting, bundledVersion: 4)
        later.value.withLock { $0 = second }
        guard case .failed = await second.ensureRegistered() else { Issue.record("expected .failed"); return }
        #expect(restarting.events.withLock { $0 } == ["version 3", "restart", "reset", "version failed"])

        registration.setSelfUpdateUnderway(false)
        _ = await registration.refresh()
        #expect(connection.asked.withLock { $0 } > 3)
    }

    /// Switching BrewxPort off in Login Items ends the old helper and the wait: the state is what Login Items says.
    @Test func loginItemsSwitchDuringTheWaitEndsIt() async {
        let clock = TestClock()
        let service = FakeService(.enabled)
        // The person switches it off while the second try is under way.
        let connection = FakeConnection(.xpc(Self.codeSigning, times: .max, then: 0)) { event in
            clock.mark(event)
            if clock.marks.filter({ $0.0 == "version failed" }).count == 2 { service.set(.requiresApproval) }
        }
        let registration = clock.registration(service, connection, bundledVersion: brewxPortHelperVersion)
        #expect(await registration.ensureRegistered() == .requiresApproval)
        #expect(service.calls.isEmpty)
        #expect(connection.asked.withLock { $0 } == 2)
    }

    /// A helper that merely didn't answer keeps today's handling: one more try on a fresh connection, then
    /// `.failed`, with no wait and no unregister.
    @Test(.timeLimit(.minutes(1))) func timeoutKeepsTodaysBehaviour() async {
        let clock = TestClock()
        let service = FakeService(.enabled)
        let connection = FakeConnection(.never)
        let registration = clock.registration(service, connection, bundledVersion: brewxPortHelperVersion,
                                              timeout: .milliseconds(200))
        guard case .failed(let message) = await registration.ensureRegistered() else {
            Issue.record("expected .failed")
            return
        }
        #expect(message.contains("didn't answer"))
        #expect(service.calls.isEmpty)
        #expect(connection.asked.withLock { $0 } == 2)
        #expect(connection.resets.withLock { $0 } == 1)
        #expect(clock.sleeps.isEmpty)
    }

    /// After an unregister, register can fail with "Operation not permitted" while Login Items shows BrewxPort
    /// switched on (VM, 2026-12-06). That reads as needing approval, never "isn't set up yet", on every read until a
    /// register works; the next registering call (a launch, a run or an administrator's Check again) tries again.
    @Test func registerNotPermittedReadsAsNeedingApproval() async {
        let errors = [
            NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM),
                    userInfo: [NSLocalizedDescriptionKey: "Operation not permitted"]),
            NSError(domain: "SMAppServiceErrorDomain", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Operation not permitted"]),
        ]
        for error in errors {
            let service = FakeService(.enabled, registerError: error)
            let registration = HelperRegistration(service: service, connection: FakeConnection(.fail))
            #expect(await registration.reinstall() == .requiresApproval, "\(error.domain)")
            #expect(service.status == .notRegistered)
            // The approval poll and coming back to the app only read; an ensure (Check again) registers again and
            // is refused again. They all keep saying so.
            #expect(await registration.refresh() == .requiresApproval)
            #expect(await registration.ensureRegistered() == .requiresApproval)
            #expect(service.calls == ["unregister", "register", "register"])
        }
        let approval = HelperStateDisplay.text(for: .requiresApproval)
        #expect(approval.contains("If it's already on, turn it off and on again."))
        #expect(HelperStateDisplay.offersLoginItems(.requiresApproval))
    }

    /// Once a register works, a helper that isn't registered reads as not set up again.
    @Test func registerThatWorksEndsTheApprovalReading() async {
        let eperm = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        let connection = FakeConnection(.version(brewxPortHelperVersion))
        let service = FakeService(.notRegistered, registerError: eperm, registerThrows: 1)
        let registration = HelperRegistration(service: service, connection: connection)
        #expect(await registration.ensureRegistered() == .requiresApproval)
        #expect(await registration.ensureRegistered() == .enabled)
        try? await service.unregister()
        #expect(await registration.refresh() == .notRegistered)
    }

    /// Any other register failure still reads as a failure with its reason.
    @Test func otherRegisterFailuresStayFailed() async {
        let other = NSError(domain: "SMAppServiceErrorDomain", code: 3,
                            userInfo: [NSLocalizedDescriptionKey: "Codesigning failure"])
        let registration = HelperRegistration(service: FakeService(.notRegistered, registerError: other),
                                              connection: FakeConnection(.fail))
        #expect(await registration.ensureRegistered() == .failed("Couldn't register the helper: Codesigning failure"))
        #expect(await registration.refresh() == .notRegistered)
    }
}
