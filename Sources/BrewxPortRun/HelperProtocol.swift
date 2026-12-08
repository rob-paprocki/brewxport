import Foundation
import Security

/// The helper's launchd Mach service (the `MachServices` key of its LaunchDaemon plist).
public let brewxPortHelperMachService = "com.brewxport.helper"

/// Bump when the protocol or the allow-list changes. A helper from version 3 on that isn't this version is asked to
/// restart onto the bundled binary, which keeps its Login Items approval. An older one can't be, and BrewxPort never
/// re-registers it on its own (ruling R20): switching BrewxPort off and on in Login Items, or a restart, replaces it
/// (`HelperCompatibility`).
public let brewxPortHelperVersion = 3

/// Info.plist key (embedded in the helper with `-sectcreate __TEXT __info_plist`) holding the code-signing
/// requirement every client must satisfy. Missing, blank or unparsable means the helper refuses every connection.
public let brewxPortClientRequirementKey = "BrewxPortClientRequirement"

/// The app's side of the helper connection. Every `reply` is called exactly once.
@objc public protocol BrewxPortHelperProtocol {
    func version(reply: @escaping @Sendable (Int) -> Void)
    /// `authorization` is `AuthorizationMakeExternalForm` output (exactly `kAuthorizationExternalFormLength` bytes)
    /// for an authorization that holds `brewxPortRunRight`. Replies `(exitCode, nil)` once `port` has run, or
    /// `(-1, errorText)` if it was refused or couldn't run.
    func runPort(authorization: Data, arguments: [String], reply: @escaping @Sendable (Int32, String?) -> Void)
    /// Sets up one package manager for the connection's user. `target` is a `SetupTarget` raw value; anything else
    /// is refused. The helper resolves the release, downloads, verifies and installs on its own: the app never sends
    /// a URL, path, checksum or user. Same authorization as `runPort`; progress lines arrive through `output`.
    /// Replies `(0, nil)` once set up, or `(-1, errorText)` if refused or failed.
    func setUpEngine(authorization: Data, target: String, reply: @escaping @Sendable (Int32, String?) -> Void)
    /// Replaces a root-owned `/Applications/BrewxPort.app` with the latest release, which must be exactly `version`.
    /// The app sends only the version: the helper checks that the asking app is that copy, looks the release up,
    /// downloads and verifies it itself. Same authorization as `runPort`; progress lines arrive through `output`.
    /// Replies `(0, nil)` once the new app is in place, or `(-1, errorText)` if refused or failed (the old app stays).
    func replaceApp(authorization: Data, version: String, reply: @escaping @Sendable (Int32, String?) -> Void)
    /// Replies true and then exits, so launchd starts the helper binary that's in the app bundle now on the next
    /// request without the registration changing. Replies false (and stays) while a root run is going.
    func restart(reply: @escaping @Sendable (Bool) -> Void)
}

/// Exported by the app on the same connection; receives `port`'s output one line at a time.
@objc public protocol BrewxPortHelperClientProtocol {
    func output(line: String, isError: Bool)
}

/// The two interfaces, built in one place so the app and the helper agree on them.
public enum HelperInterfaces {
    /// Pins the classes NSXPC may decode for `runPort`'s `arguments`, `setUpEngine`'s `target` and `replaceApp`'s
    /// `version`, so a hostile peer can't smuggle a non-string in (which would trap when it bridges to `String`).
    public static func helper() -> NSXPCInterface {
        let interface = NSXPCInterface(with: BrewxPortHelperProtocol.self)
        let classes = NSSet(array: [NSArray.self, NSString.self]) as! Set<AnyHashable>
        interface.setClasses(classes,
                             for: #selector(BrewxPortHelperProtocol.runPort(authorization:arguments:reply:)),
                             argumentIndex: 1, ofReply: false)
        interface.setClasses(NSSet(array: [NSString.self]) as! Set<AnyHashable>,
                             for: #selector(BrewxPortHelperProtocol.setUpEngine(authorization:target:reply:)),
                             argumentIndex: 1, ofReply: false)
        interface.setClasses(NSSet(array: [NSString.self]) as! Set<AnyHashable>,
                             for: #selector(BrewxPortHelperProtocol.replaceApp(authorization:version:reply:)),
                             argumentIndex: 1, ofReply: false)
        return interface
    }

    public static func client() -> NSXPCInterface {
        NSXPCInterface(with: BrewxPortHelperClientProtocol.self)
    }
}

public enum HelperClientRequirement {
    /// The trimmed `BrewxPortClientRequirement` string from the helper's Info.plist, or nil when it's missing, blank
    /// or doesn't parse as a code-signing requirement. Nil means the helper accepts no connection at all.
    public static func read(from infoDictionary: [String: Any]?) -> String? {
        guard let raw = infoDictionary?[brewxPortClientRequirementKey] as? String else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
              requirement != nil else { return nil }
        return text
    }
}

public enum HelperCompatibility {
    public enum Verdict: Sendable, Equatable {
        /// The installed helper speaks the bundled app's protocol.
        case same
        /// Another version from 3 on, older or newer than the app: it knows `restart`, and restarting it brings up
        /// the bundled binary with the approval kept.
        case restartable
        /// Version 2 and earlier: too old to restart. Re-registering costs the approval and, after the bundle was
        /// replaced, fails (VM, 2026-12-06), so only Login Items or a restart replaces it (ruling R20).
        case incompatible
    }

    /// The first helper version that answers `restart`.
    public static let firstRestartable = 3

    public static func check(installed: Int, bundled: Int) -> Verdict {
        if installed == bundled { return .same }
        return installed >= firstRestartable ? .restartable : .incompatible
    }
}

public enum HelperError: Error, Equatable, Sendable {
    /// A token (or argv shape) outside the allow-list. The associated value is the offending token.
    case notAllowed(String)
    /// The authorization didn't hold `brewxPortRunRight`, or the helper couldn't define the right.
    case notAuthorized
    /// `port` or one of the directories above it isn't safely root-owned. The value says what's wrong.
    case badExecutable(String)

    /// Text for the reply's error string.
    public var message: String {
        switch self {
        case .notAllowed(let token): "Not allowed in a root command: \(token)"
        case .notAuthorized: "Not authorized. Enter your administrator password again."
        case .badExecutable(let detail): "MacPorts' port command isn't safe to run as root: \(detail)"
        }
    }
}
