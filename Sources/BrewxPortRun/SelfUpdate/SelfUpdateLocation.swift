import Foundation

/// What the app can learn about the copy it's running from, kept apart from the decision so it can be tested.
public struct BundleFacts: Equatable, Sendable {
    public var bundle: URL
    public var translocated: Bool
    public var quarantined: Bool
    public var readOnlyVolume: Bool
    public var ownerUID: uid_t
    public var userUID: uid_t
    public var parentWritable: Bool
    public var bundleWritable: Bool
    /// The person's home folder, so a copy in their own `~/Applications` is known to be in place. Nil when unknown.
    public var home: URL?

    public init(bundle: URL, translocated: Bool, quarantined: Bool, readOnlyVolume: Bool, ownerUID: uid_t,
                userUID: uid_t, parentWritable: Bool, bundleWritable: Bool, home: URL? = nil) {
        self.bundle = bundle
        self.translocated = translocated
        self.quarantined = quarantined
        self.readOnlyVolume = readOnlyVolume
        self.ownerUID = ownerUID
        self.userUID = userUID
        self.parentWritable = parentWritable
        self.bundleWritable = bundleWritable
        self.home = home
    }
}

/// Where the running copy can update from.
public enum SelfUpdateLocation: Equatable, Sendable {
    /// The person can replace it themselves.
    case userOwned(URL)
    /// `/Applications/BrewxPort.app` owned by root: the helper replaces it, after a password.
    case systemOwned(URL)
    case cantUpdate(reason: String)

    static let moveToApplications = "Move BrewxPort to your Applications folder, then open it from there to update it."
    /// For a copy already in Applications that this account can't replace and that isn't the system's (ruling R24):
    /// moving it wouldn't help. Usually another account on the Mac installed it.
    static let notThisAccounts = "This copy of BrewxPort is already in Applications, but this account can't replace "
        + "it. If another account on this Mac installed it, update it from that account. Otherwise, install the new "
        + "version by hand."
    static let systemPath = "/Applications/BrewxPort.app"

    /// A copy that was never moved (translocated, still quarantined from a download, or on a read-only volume such
    /// as a disk image) can't be replaced in place, and neither can one the person can't write to. All get the same
    /// advice, and nothing is downloaded for them. Inside an Applications folder the quarantine flag doesn't count:
    /// Gatekeeper leaves it on an app the person already approved, and an app that was never approved can't be
    /// running from there. Ruling R24: a copy already at `/Applications/BrewxPort.app` or `~/Applications/
    /// BrewxPort.app` that this account can't replace and that isn't root-owned gets its own advice
    /// (`notThisAccounts`), since moving it wouldn't help.
    public static func classify(_ facts: BundleFacts) -> SelfUpdateLocation {
        let stuck = SelfUpdateLocation.cantUpdate(reason: moveToApplications)
        let bundle = facts.bundle.standardizedFileURL
        let installed = bundle.deletingLastPathComponent().lastPathComponent == "Applications"
        if facts.translocated || (facts.quarantined && !installed) || facts.readOnlyVolume { return stuck }
        if bundle.path == systemPath, facts.ownerUID == 0, facts.userUID != 0 { return .systemOwned(bundle) }
        if facts.ownerUID == facts.userUID, facts.parentWritable, facts.bundleWritable { return .userOwned(bundle) }
        if facts.ownerUID != 0, isInPlace(bundle, home: facts.home) { return .cantUpdate(reason: notThisAccounts) }
        return stuck
    }

    /// `/Applications/BrewxPort.app`, or `BrewxPort.app` in the person's own `~/Applications`.
    static func isInPlace(_ bundle: URL, home: URL?) -> Bool {
        if bundle.path == systemPath { return true }
        guard let home else { return false }
        return bundle.path == home.standardizedFileURL.appendingPathComponent("Applications/BrewxPort.app").path
    }

    /// `SecTranslocateIsTranslocatedURL` isn't exposed to Swift (it's not in the Security module's public headers),
    /// so a translocated copy is recognised by the `AppTranslocation` folder Gatekeeper mounts it under.
    static func pathIsTranslocated(_ url: URL) -> Bool {
        url.standardizedFileURL.pathComponents.contains("AppTranslocation")
    }

    /// Reads the facts for `bundle` from the file system.
    public static func liveFacts(for bundle: URL, userUID: uid_t) -> BundleFacts {
        let path = bundle.path
        var info = stat()
        let owner: uid_t = lstat(path, &info) == 0 ? info.st_uid : uid_t.max
        let quarantined = getxattr(path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0
        let readOnly = (try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? true
        let parent = bundle.deletingLastPathComponent().path
        return BundleFacts(bundle: bundle, translocated: pathIsTranslocated(bundle), quarantined: quarantined,
                           readOnlyVolume: readOnly, ownerUID: owner, userUID: userUID,
                           parentWritable: access(parent, W_OK) == 0, bundleWritable: access(path, W_OK) == 0,
                           home: URL(fileURLWithPath: NSHomeDirectory()))
    }
}
