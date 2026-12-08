import Foundation
import Security

/// What a failed helper call says about the helper process, read from the NSXPC error (ruling R19). It lives here, not
/// with the live connection, so it's tested with hand-made errors.
public enum HelperCallFailure: Equatable, Sendable {
    /// NSXPC dropped the helper's messages because the helper didn't satisfy the app's code-signing requirement
    /// (`NSXPCConnectionCodeSigningRequirementFailure`). Seen when a helper outlived its program file, because
    /// BrewxPort was replaced while it ran: its code can't be validated any more (errSecCSNoSuchCode, -67065).
    case codeSigning
    /// The connection was interrupted or invalidated: the helper exited, or refused the connection because it's on
    /// its way out (`HelperLifecycle`). Asked again the same way as `codeSigning`.
    case connectionLost
    /// Anything else, including a refusal the helper sent.
    case other

    public static func of(_ error: any Error) -> HelperCallFailure {
        if let live = error as? LiveHelperError { return live.failure }
        let error = error as NSError
        guard error.domain == NSCocoaErrorDomain else { return .other }
        switch error.code {
        case NSXPCConnectionCodeSigningRequirementFailure:
            return .codeSigning
        case NSXPCConnectionInterrupted, NSXPCConnectionInvalid:
            // The connection may be invalidated with the signature check as its underlying reason.
            return underlyingCodeSigning(error) ? .codeSigning : .connectionLost
        default:
            return .other
        }
    }

    /// The error's domain and code, and its underlying error's, for a log line marked public. Which of them NSXPC
    /// uses for a helper whose file is gone is for a VM round to confirm.
    public static func summary(of error: any Error) -> String {
        let error = error as NSError
        guard let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError else {
            return "\(error.domain) \(error.code)"
        }
        return "\(error.domain) \(error.code), underlying \(underlying.domain) \(underlying.code)"
    }

    private static func underlyingCodeSigning(_ error: NSError) -> Bool {
        guard let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError else { return false }
        if underlying.domain == NSCocoaErrorDomain {
            return underlying.code == NSXPCConnectionCodeSigningRequirementFailure
        }
        return underlying.domain == NSOSStatusErrorDomain
            && [Int(errSecCSNoSuchCode), Int(errSecCSReqFailed)].contains(underlying.code)
    }
}

/// A helper call that failed for a reason other than the authorization. Its text is what the log and the screen show:
/// as a `LocalizedError` it reaches `localizedDescription`, so the screen never says "(BrewxPort.LiveHelperError error
/// 1.)" (VM, 2026-12-06).
public struct LiveHelperError: LocalizedError, CustomStringConvertible, Sendable {
    public let description: String
    /// What the XPC error said about the helper; `.other` for a refusal the helper sent.
    public let failure: HelperCallFailure

    public init(description: String, failure: HelperCallFailure = .other) {
        self.description = description
        self.failure = failure
    }

    public var errorDescription: String? { description }

    /// The connection's error handler ran instead of the reply.
    public static func unreachable(_ error: any Error) -> LiveHelperError {
        LiveHelperError(description: "Couldn't reach BrewxPort's helper: \(error.localizedDescription)",
                        failure: HelperCallFailure.of(error))
    }
}
