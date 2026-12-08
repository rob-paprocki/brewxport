import Foundation
import os
import BrewxPortCore
import BrewxPortRun
import Synchronization

let helperLog = Logger(subsystem: "com.brewxport.helper", category: "helper")

/// The only environment `port` gets as root.
let portEnvironment = ["PATH": "/opt/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"]

/// The app's exported `BrewxPortHelperClientProtocol` proxy. NSXPC proxies can be messaged from any thread.
struct ClientSink: @unchecked Sendable {
    let proxy: BrewxPortHelperClientProtocol

    func send(_ event: OutputEvent) {
        switch event {
        case .stdout(let line): proxy.output(line: line, isError: false)
        case .stderr(let line): proxy.output(line: line, isError: true)
        }
    }
}

/// One per accepted connection. Every XPC argument is hostile until the checks in `refusal` pass.
final class HelperService: NSObject, BrewxPortHelperProtocol, Sendable {
    private struct State {
        var sink: ClientSink?
        var run: Task<Void, Never>?
        var invalidated = false
    }

    private let peer: pid_t
    /// The connection's effective uid: who setup installs for. Never taken from the request.
    private let requester: uid_t
    /// The client's audit token, read when the connection was accepted (`HelperClient.auditToken`). Nil refuses
    /// `replaceApp`.
    private let clientToken: Data?
    private let rightReady: Bool
    private let gate: RunGate
    /// Ends the process shortly after a `restart` reply has gone out (main.swift).
    private let exitForRestart: @Sendable () -> Void
    /// Shared by every connection: counts the calls in flight, so a helper whose program file was replaced exits only
    /// once none is left (R19).
    private let lifecycle: HelperLifecycle
    private let state: Mutex<State>

    init(peer: pid_t, requester: uid_t, clientToken: Data?, rightReady: Bool, gate: RunGate, sink: ClientSink?,
         lifecycle: HelperLifecycle, exitForRestart: @escaping @Sendable () -> Void) {
        self.peer = peer
        self.requester = requester
        self.clientToken = clientToken
        self.rightReady = rightReady
        self.gate = gate
        self.lifecycle = lifecycle
        self.exitForRestart = exitForRestart
        self.state = Mutex(State(sink: sink))
    }

    /// `reply`, counted as a call in flight until it has gone out, every refusal included. Nil while the helper waits
    /// to exit: the call is refused with `HelperLifecycle.leavingMessage` instead, so it starts no new work.
    private func tracked(_ reply: @escaping @Sendable (Int32, String?) -> Void)
        -> (@Sendable (Int32, String?) -> Void)? {
        guard lifecycle.callBegan() else {
            helperLog.notice("pid \(self.peer): refused, the helper is exiting because its program file changed")
            return nil
        }
        let lifecycle = self.lifecycle
        let replied = Mutex(false)
        return { code, text in
            reply(code, text)
            // NSXPC calls a reply once; ending the call twice would let the helper exit under another one.
            let first = replied.withLock { done -> Bool in
                defer { done = true }
                return !done
            }
            if first { lifecycle.callEnded() }
        }
    }

    func version(reply: @escaping @Sendable (Int) -> Void) {
        reply(brewxPortHelperVersion)
    }

    func runPort(authorization: Data, arguments: [String], reply: @escaping @Sendable (Int32, String?) -> Void) {
        guard let reply = tracked(reply) else { return reply(-1, HelperLifecycle.leavingMessage) }
        // Defense in depth: the app already refuses standard users, but the helper's right accepts any admin's
        // password, so check the requester here, before the authorization or the arguments are looked at.
        if let refusal = AdminMembership.refusal(uid: requester, for: .runPort) {
            helperLog.error("pid \(self.peer): refused, uid \(self.requester) isn't an administrator")
            reply(-1, refusal)
            return
        }
        guard gate.tryEnter() else {
            helperLog.notice("pid \(self.peer): refused, another run is in progress")
            reply(-1, "BrewxPort's helper is busy with another run. Try again when it finishes.")
            return
        }
        if let refusal = refusal(authorization: authorization, arguments: arguments) {
            gate.leave()
            reply(-1, refusal)
            return
        }
        helperLog.notice("pid \(self.peer): running port \(arguments.joined(separator: " "), privacy: .public)")
        let task = Task { [self] in
            let (code, error) = await run(arguments)
            // Open the gate before replying: the app sends its next port step as soon as the reply arrives, and
            // must not be told another run is in progress.
            gate.leave()
            helperLog.notice("pid \(self.peer): port finished, exit \(code), \(error ?? "no error", privacy: .public)")
            reply(code, error)
        }
        // If the app went away before the task was recorded, cancel it straight away.
        let cancelNow = state.withLock { s in
            s.run = task
            return s.invalidated
        }
        if cancelNow { task.cancel() }
    }

    func setUpEngine(authorization: Data, target: String, reply: @escaping @Sendable (Int32, String?) -> Void) {
        guard let reply = tracked(reply) else { return reply(-1, HelperLifecycle.leavingMessage) }
        guard gate.tryEnter() else {
            helperLog.notice("pid \(self.peer): setup refused, another run is in progress")
            reply(-1, "BrewxPort's helper is busy with another run. Try again when it finishes.")
            return
        }
        if let refusal = authorizationRefusal(authorization) {
            gate.leave()
            reply(-1, refusal)
            return
        }
        guard let setupTarget = SetupTarget(rawValue: target) else {
            gate.leave()
            helperLog.error("pid \(self.peer): refused setup of an unknown target (\(target.prefix(40), privacy: .public))")
            reply(-1, "BrewxPort's helper doesn't know how to set that up.")
            return
        }
        if let refusal = AdminMembership.refusal(uid: requester, for: .setUp) {
            gate.leave()
            helperLog.error("pid \(self.peer): refused setup, uid \(self.requester) isn't an administrator")
            reply(-1, refusal)
            return
        }
        guard let userName = Self.userName(of: requester) else {
            gate.leave()
            helperLog.error("pid \(self.peer): refused setup, no account for uid \(self.requester)")
            reply(-1, "BrewxPort's helper couldn't find your user account.")
            return
        }
        helperLog.notice("pid \(self.peer): setting up \(setupTarget.rawValue, privacy: .public) for uid \(self.requester)")
        let task = Task { [self] in
            let runner = EngineSetupRunner.live { [self] event in
                state.withLock { $0.sink }?.send(event)
            }
            let uid = requester
            var failure: String?
            do throws(SetupError) {
                try await runner.setUp(setupTarget, forUID: uid, userName: userName) { [self] line in
                    state.withLock { $0.sink }?.send(.stdout(line))
                }
            } catch {
                failure = error.message
            }
            gate.leave()
            helperLog.notice("pid \(self.peer): setup of \(setupTarget.rawValue, privacy: .public) finished: \(failure ?? "set up", privacy: .public)")
            reply(failure == nil ? 0 : -1, failure)
        }
        let cancelNow = state.withLock { s in
            s.run = task
            return s.invalidated
        }
        if cancelNow { task.cancel() }
    }

    /// Admission (administrator, gate, authorization) here; every check on the version, the asking app and the
    /// release, the download and the swap in `HelperAppReplacer`. The asking app's path comes from the audit token
    /// read when the connection was accepted, and the test feed from the requester's own preferences. The swap
    /// replaces the helper's own program file too, so after one the helper exits once the reply is out (R19); the
    /// relaunched app reaches the new binary.
    func replaceApp(authorization: Data, version: String, reply: @escaping @Sendable (Int32, String?) -> Void) {
        guard let reply = tracked(reply) else { return reply(-1, HelperLifecycle.leavingMessage) }
        if let refusal = HelperAdmission.admit(uid: requester, for: .replaceApp, gate: gate,
                                               authorize: { authorizationRefusal(authorization) }) {
            helperLog.error("pid \(self.peer): update refused: \(refusal, privacy: .public)")
            reply(-1, refusal)
            return
        }
        guard let userName = Self.userName(of: requester) else {
            gate.leave()
            helperLog.error("pid \(self.peer): update refused, no account for uid \(self.requester)")
            reply(-1, "BrewxPort's helper couldn't find your user account.")
            return
        }
        let client = clientToken.flatMap(HelperClient.bundlePath(auditToken:))
        helperLog.notice("""
            pid \(self.peer): updating \(client ?? "(unknown client)", privacy: .public) to \
            \(version.prefix(40), privacy: .public) for uid \(self.requester)
            """)
        let task = Task { [self] in
            let send: @Sendable (OutputEvent) -> Void = { [self] event in state.withLock { $0.sink }?.send(event) }
            let replacer = HelperAppReplacer.live(userName: userName, onOutput: send)
            var failure: String?
            do throws(SelfUpdateError) {
                try await replacer.replace(version: version, client: client) { send(.stdout($0)) }
            } catch {
                failure = error.message
            }
            gate.leave()
            helperLog.notice("pid \(self.peer): update finished: \(failure ?? "replaced", privacy: .public)")
            if failure == nil, case .refuse(let reason) = lifecycle.check() {
                helperLog.notice("pid \(self.peer): \(reason.rawValue, privacy: .public); exiting after this reply")
            }
            reply(failure == nil ? 0 : -1, failure)
        }
        let cancelNow = state.withLock { s in
            s.run = task
            return s.invalidated
        }
        if cancelNow { task.cancel() }
    }

    /// No authorization: it changes nothing but which binary answers the next request, and the connection's
    /// code-signing requirement still applies. It takes the run gate and never gives it back, so it can't cut a root
    /// run short (it answers false then) and no run can start before the process exits.
    func restart(reply: @escaping @Sendable (Bool) -> Void) {
        guard gate.tryEnter() else {
            helperLog.notice("pid \(self.peer): restart refused, a run is in progress")
            reply(false)
            return
        }
        helperLog.notice("pid \(self.peer): restarting for uid \(self.requester)")
        reply(true)
        exitForRestart()
    }

    /// The account name for `uid`, from the user database (`getpwuid_r`).
    private static func userName(of uid: uid_t) -> String? {
        UserDatabase.entry(for: uid)?.name
    }

    /// The connection is gone: kill the running `port` (its whole process group) and drop the client proxy.
    func connectionInvalidated() {
        let run = state.withLock { s in
            s.invalidated = true
            s.sink = nil
            return s.run
        }
        if let run {
            helperLog.notice("pid \(self.peer): connection closed, cancelling the run")
            run.cancel()
        }
    }

    /// The right must be installed and `authorization` must hold it. Shared by every root request. Nil means go.
    private func authorizationRefusal(_ authorization: Data) -> String? {
        guard rightReady else {
            helperLog.error("pid \(self.peer): refused, the \(brewxPortRunRight, privacy: .public) right isn't installed")
            return "The helper couldn't set up its authorization right. Quit and reopen BrewxPort, then click Check again."
        }
        do {
            try HelperAuthorization.authorize(externalForm: authorization) { detail in
                helperLog.error("pid \(self.peer): not authorized: \(detail, privacy: .public)")
            }
            return nil
        } catch let error as HelperError {
            helperLog.error("pid \(self.peer): refused: \(error.message, privacy: .public)")
            return error.message
        } catch {
            helperLog.error("pid \(self.peer): refused: \(String(describing: error), privacy: .public)")
            return "Refused: \(error.localizedDescription)"
        }
    }

    /// Authorization first, on every call, then argv, then the executable. Nil means go.
    private func refusal(authorization: Data, arguments: [String]) -> String? {
        if let refusal = authorizationRefusal(authorization) { return refusal }
        do {
            try HelperRequestValidator.validate(arguments: arguments)
            try HelperRequestValidator.validateInstallation(
                attributes: HelperRequestValidator.fileSystemAttributes,
                readHead: HelperRequestValidator.readScriptHead)
            return nil
        } catch let error as HelperError {
            helperLog.error("pid \(self.peer): refused: \(error.message, privacy: .public)")
            return error.message
        } catch {
            helperLog.error("pid \(self.peer): refused: \(String(describing: error), privacy: .public)")
            return "Refused: \(error.localizedDescription)"
        }
    }

    /// Runs `port` with a bare environment, cwd `/` (so a bare name can't resolve to a Portfile directory) and
    /// stdin from /dev/null. No timeout: a source build can take hours. Cancellation ends it.
    private func run(_ arguments: [String]) async -> (Int32, String?) {
        let options = RunOptions(environment: portEnvironment, workingDirectory: "/")
        do {
            let code = try await ProcessRunner().stream(
                URL(fileURLWithPath: HelperRequestValidator.portPath), arguments, options: options
            ) { [self] event in
                state.withLock { $0.sink }?.send(event)
            }
            return (code, nil)
        } catch is CancellationError {
            return (-1, "The run was stopped because BrewxPort disconnected.")
        } catch {
            return (-1, "Couldn't run port: \(error)")
        }
    }
}

final class ListenerDelegate: NSObject, NSXPCListenerDelegate, Sendable {
    /// Nil refuses every connection (missing, blank or unparsable `BrewxPortClientRequirement`).
    private let requirement: String?
    private let rightReady: Bool
    private let gate = RunGate()
    private let lifecycle: HelperLifecycle
    private let exitForRestart: @Sendable () -> Void

    init(requirement: String?, rightReady: Bool, lifecycle: HelperLifecycle,
         exitForRestart: @escaping @Sendable () -> Void) {
        self.requirement = requirement
        self.rightReady = rightReady
        self.lifecycle = lifecycle
        self.exitForRestart = exitForRestart
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let pid = connection.processIdentifier
        // R19: a helper whose program file was replaced can't be validated by the app, so it makes way. The app
        // sees the refusal as a dropped connection and asks again; launchd then starts the new binary.
        if case .refuse(let reason) = lifecycle.check() {
            helperLog.notice("refused pid \(pid): \(reason.rawValue, privacy: .public); exiting once nothing runs")
            return false
        }
        guard let requirement else {
            helperLog.error("refused pid \(pid): no usable \(brewxPortClientRequirementKey, privacy: .public) in Info.plist")
            return false
        }
        // The listener already enforces this; setting it per connection too costs nothing.
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = HelperInterfaces.helper()
        connection.remoteObjectInterface = HelperInterfaces.client()
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            helperLog.error("pid \(pid): client proxy error: \(error.localizedDescription, privacy: .public)")
        } as? BrewxPortHelperClientProtocol
        let token = HelperClient.auditToken(of: connection)
        if token == nil { helperLog.error("pid \(pid): no audit token; BrewxPort updates are refused") }
        let service = HelperService(peer: pid, requester: connection.effectiveUserIdentifier, clientToken: token,
                                    rightReady: rightReady, gate: gate, sink: proxy.map(ClientSink.init),
                                    lifecycle: lifecycle, exitForRestart: exitForRestart)
        connection.exportedObject = service
        connection.invalidationHandler = { [weak service] in service?.connectionInvalidated() }
        connection.interruptionHandler = { [weak service] in service?.connectionInvalidated() }
        helperLog.notice("accepted pid \(pid), uid \(connection.effectiveUserIdentifier)")
        connection.resume()
        return true
    }
}
