import Foundation
import Security
import Synchronization

/// One root run at a time across every connection. A second request is refused, not queued.
public final class RunGate: Sendable {
    /// The refusal a request gets while another run holds the gate.
    public static let busyMessage = "BrewxPort's helper is busy with another run. Try again when it finishes."

    private let busy = Mutex(false)

    public init() {}

    public func tryEnter() -> Bool {
        busy.withLock { busy in
            if busy { return false }
            busy = true
            return true
        }
    }

    public func leave() { busy.withLock { $0 = false } }
}

/// The first checks of a root request, in the order that matters. It lives here, not in the helper executable, so
/// the order and the gate handling are tested.
public enum HelperAdmission {
    /// Administrator first (the helper's right accepts any admin's password while the requester may be a standard
    /// user), then the gate, then `authorize` (nil means authorized, otherwise the refusal text). Every refusal after
    /// the gate was entered leaves it again, so a refused request never blocks the next one. Nil means go, and the
    /// caller then holds the gate and must leave it when the run ends.
    public static func admit(uid: uid_t, for action: AdminMembership.RootAction, gate: RunGate,
                             isAdmin: (uid_t) -> Bool? = AdminMembership.isAdmin(uid:),
                             authorize: () -> String?) -> String? {
        if let refusal = AdminMembership.refusal(uid: uid, for: action, isAdmin: isAdmin) { return refusal }
        guard gate.tryEnter() else { return RunGate.busyMessage }
        if let refusal = authorize() {
            gate.leave()
            return refusal
        }
        return nil
    }
}

/// Which code is on the other end of a helper connection, from the kernel rather than from anything it sends.
public enum HelperClient {
    /// The connecting process's audit token. NSXPCConnection has no public accessor for it (the SDK exposes only
    /// `auditSessionIdentifier`), so it's read through key-value coding of NSXPCConnection's `auditToken` property,
    /// and only after checking that the property exists, so a future macOS without it refuses instead of raising.
    /// The value must be exactly an `audit_token_t` naming the connection's own pid. Anything else is nil, and nil
    /// refuses the request. A pid alone is never used: it can be reused by another process.
    public static func auditToken(of connection: NSXPCConnection) -> Data? {
        guard connection.responds(to: NSSelectorFromString("auditToken")),
              let value = connection.value(forKey: "auditToken") as? NSValue else { return nil }
        var size = 0
        NSGetSizeAndAlignment(value.objCType, &size, nil)
        guard size == MemoryLayout<audit_token_t>.size else { return nil }
        var token = audit_token_t()
        value.getValue(&token, size: size)
        // audit_token_t.val[5] is the pid (see audit_token_to_pid in libbsm).
        guard pid_t(bitPattern: token.val.5) == connection.processIdentifier else { return nil }
        return withUnsafeBytes(of: &token) { Data($0) }
    }

    /// The on-disk path of the code `auditToken` names (for an app, its bundle), through
    /// `SecCodeCopyGuestWithAttributes` with `kSecGuestAttributeAudit` and `SecCodeCopyPath`. The token carries the
    /// pid version, so a process that exited and had its pid reused is never the one described. Nil on any failure.
    public static func bundlePath(auditToken: Data) -> String? {
        guard auditToken.count == MemoryLayout<audit_token_t>.size else { return nil }
        let attributes = [kSecGuestAttributeAudit: auditToken] as CFDictionary
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else {
            return nil
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var url: CFURL?
        guard SecCodeCopyPath(staticCode, [], &url) == errSecSuccess, let url else { return nil }
        return (url as URL).path
    }
}
