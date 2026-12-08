import Foundation
import BrewxPortCore

/// The helper's side of "update a root-owned BrewxPort": replaces `/Applications/BrewxPort.app` with the latest
/// release, as root.
///
/// The app sends only a version. Everything else is worked out here, cheapest refusal first: the version must be a
/// plain `x.y.z`; the asking app (from its audit token, never from the request) must be exactly
/// `/Applications/BrewxPort.app`, a real folder owned by root; the live release must offer exactly that version as
/// newer than the installed copy; the zip is downloaded and verified in the helper's root-only folder against the
/// helper's own team (`SelfUpdatePackage`); and only then is the app swapped in, root-owned, after the destination is
/// checked once more right before the exchange (ruling R24). Any failure leaves the old app as it was, except one
/// `replaceItemAt` reports after the exchange (ruling R23), and removes the work folder.
public struct HelperAppReplacer: Sendable {
    /// The release the installed copy (version `running`) would be offered, or nil.
    public typealias Latest = @Sendable (_ running: String) async throws -> SelfUpdateOffer?
    /// Downloads, verifies and stages `offer`; returns the staged app inside a work folder the replacer removes.
    public typealias Prepare = @Sendable (_ offer: SelfUpdateOffer, _ running: String,
                                          _ log: @Sendable (String) -> Void) async throws(SelfUpdateError) -> URL
    /// Puts the staged app at `destination`, calling `beforeExchange` right before the exchange itself (after the
    /// staged app is made safe); its throw stops the swap with the old app still there.
    public typealias Swap = @Sendable (_ destination: URL, _ staged: URL, _ beforeExchange: () throws -> Void) throws
        -> Void

    /// The only copy the helper ever replaces.
    public static let destination = SelfUpdateLocation.systemPath
    /// The refusal when `destination` isn't a real folder owned by root.
    static let notSystemOwned = "BrewxPort's helper won't replace \(destination) because it isn't owned by the system."
    /// The preference VM rounds use to feed an unpublished release (a `file://` release JSON).
    public static let testFeedKey = "BrewxPortTestUpdateFeed"
    static let appDomain = "com.brewxport.app"

    private let owner: @Sendable (String) -> uid_t?
    private let installedVersion: @Sendable (String) -> String?
    private let latest: Latest
    private let prepare: Prepare
    private let swap: Swap

    /// `owner` is the uid owning a real folder at a path (nil when it's missing, a link or not a folder);
    /// `installedVersion` reads a bundle's `CFBundleShortVersionString`.
    public init(owner: @escaping @Sendable (String) -> uid_t?,
                installedVersion: @escaping @Sendable (String) -> String?,
                latest: @escaping Latest, prepare: @escaping Prepare, swap: @escaping Swap) {
        self.owner = owner
        self.installedVersion = installedVersion
        self.latest = latest
        self.prepare = prepare
        self.swap = swap
    }

    /// `client` is the asking app's bundle path from its connection's audit token (nil when it couldn't be read).
    public func replace(version: String, client: String?,
                        log: @escaping @Sendable (String) -> Void) async throws(SelfUpdateError) {
        guard Self.isPlainVersion(version) else {
            throw .cantUpdate("That isn't a BrewxPort version number. The helper changed nothing.")
        }
        guard client == Self.destination else {
            throw .cantUpdate("BrewxPort's helper only updates \(Self.destination), and only when you're running "
                              + "that copy.")
        }
        guard owner(Self.destination) == 0 else { throw .cantUpdate(Self.notSystemOwned) }
        guard let installed = installedVersion(Self.destination) else {
            throw .cantUpdate("BrewxPort's helper couldn't read the version of \(Self.destination).")
        }
        let offer: SelfUpdateOffer?
        do {
            offer = try await latest(installed)
        } catch {
            let reason = (error as? SetupError)?.message ?? error.localizedDescription
            throw .network("BrewxPort's helper couldn't look up the latest release: \(reason)")
        }
        guard let offer, offer.version == version else {
            throw .cantUpdate("BrewxPort \(version) isn't the latest release any more, so the helper didn't install "
                              + "it. Check for updates again.")
        }

        let staged = try await prepare(offer, installed, log)
        let work = staged.deletingLastPathComponent().deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: work) }
        // Stop or a closed connection after the download: the old app stays.
        guard !Task.isCancelled else {
            throw .cantUpdate("The update was stopped before BrewxPort was replaced.")
        }
        log("Installing BrewxPort \(version)…")
        do {
            try swap(URL(fileURLWithPath: Self.destination), staged) {
                // Again, right before the exchange (ruling R24): the download takes a while, and the folder could
                // have been swapped for a link or a person's folder since the first check.
                guard owner(Self.destination) == 0 else { throw SelfUpdateError.cantUpdate(Self.notSystemOwned) }
            }
        } catch let refusal as SelfUpdateError {
            throw refusal
        } catch {
            throw .swapFailed(SelfUpdateError.swapFailedText + error.localizedDescription)
        }
        log("BrewxPort \(version) is installed.")
    }

    // MARK: checks

    /// `^[0-9]+\.[0-9]+\.[0-9]+$`, checked byte by byte so no other digit, sign, space or newline gets through.
    static func isPlainVersion(_ text: String) -> Bool {
        let digits = UInt8(ascii: "0")...UInt8(ascii: "9")
        let parts = Array(text.utf8).split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        return parts.count == 3 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(digits.contains) }
    }

    /// The owner of a real folder at `path` (`lstat`, so a link to a root-owned folder doesn't count); nil otherwise.
    static func plainFolderOwner(_ path: String) -> uid_t? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return info.st_uid
    }

    /// `CFBundleShortVersionString` from the bundle's Info.plist, or nil.
    public static func bundleVersion(_ path: String) -> String? {
        let plist = URL(fileURLWithPath: path).appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return info["CFBundleShortVersionString"] as? String
    }

    /// A preference value as a test feed: only a `file://` URL string counts.
    public static func feedOverride(from value: Any?) -> URL? {
        guard let text = value as? String, let url = URL(string: text), url.isFileURL else { return nil }
        return url
    }

    /// The requester's own `BrewxPortTestUpdateFeed`, read from their preferences by user name: never from the
    /// request, and never the helper's (root's) own.
    static func testFeed(userName: String) -> URL? {
        feedOverride(from: CFPreferencesCopyValue(testFeedKey as CFString, appDomain as CFString,
                                                  userName as CFString, kCFPreferencesAnyHost))
    }

    // MARK: the swap

    /// Makes every entry of the staged app safe to be root's (`secure`), runs `beforeExchange`, then swaps the app into
    /// `destination` with `FileManager.replaceItemAt`. A failure in the first two parts, an unreadable folder
    /// included, leaves the old app as it was; `replaceItemAt` exchanges the two by renaming, so the old app stays
    /// whole until the new one is in place. It uses the new app's metadata only: by default it would merge the old
    /// app's permissions onto it.
    public static func swapIn(_ staged: URL, at destination: URL, owner: uid_t, group: gid_t,
                              beforeExchange: () throws -> Void = {}) throws {
        var walkError: Error?
        let walker = FileManager.default.enumerator(at: staged, includingPropertiesForKeys: nil) { _, error in
            walkError = error
            return false
        }
        guard let walker else { throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: staged.path]) }
        var paths = [staged.path]
        while let url = walker.nextObject() as? URL {
            paths.append(url.path)
        }
        if let walkError { throw walkError }
        for path in paths {
            try secure(path, owner: owner, group: group)
        }
        try beforeExchange()
        _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged, options: .usingNewMetadataOnly)
    }

    /// One entry, never following a link: hands it to `owner`:`group`, takes away setuid, setgid, sticky and group or
    /// other write, and removes any extended ACL. A release zip can carry the bits and the ACLs (ditto keeps both as
    /// root) and neither codesign nor Gatekeeper looks at them, so without this a genuine release could install a
    /// setuid-root tool or a root-owned file anyone may write. The mode is read before the chown, which may clear
    /// setuid itself, so it's masked rather than put back. Runs the same as the user in tests.
    static func secure(_ path: String, owner: uid_t, group: gid_t) throws {
        var info = stat()
        guard lstat(path, &info) == 0, lchown(path, owner, group) == 0 else { throw posixError(path) }
        let mode = info.st_mode & 0o7777
        let unsafeBits: mode_t = 0o7022
        if info.st_mode & S_IFMT != S_IFLNK, mode & unsafeBits != 0, chmod(path, mode & ~unsafeBits) != 0 {
            throw posixError(path)
        }
        try removeACL(path)
    }

    /// Removes `path`'s own extended ACL (a link's, not its target's). An entry without one is left as it is.
    private static func removeACL(_ path: String) throws {
        guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else {
            if errno == ENOENT { return }
            throw posixError(path)
        }
        acl_free(UnsafeMutableRawPointer(acl))
        guard let empty = acl_init(0) else { throw posixError(path) }
        defer { acl_free(UnsafeMutableRawPointer(empty)) }
        guard acl_set_link_np(path, ACL_TYPE_EXTENDED, empty) == 0 else { throw posixError(path) }
    }

    private static func posixError(_ path: String) -> Error {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "\(path): \(String(cString: strerror(errno)))"])
    }

    // MARK: live

    /// The helper's replacer for the requester `userName`: GitHub (or their test feed), the root-only downloads
    /// folder Engine Setup uses, the helper's own team, and a root:wheel swap. `onOutput` gets the tools' output.
    public static func live(userName: String, onOutput: @escaping @Sendable (OutputEvent) -> Void)
        -> HelperAppReplacer {
        let source = SelfUpdateSource.live(feedOverride: testFeed(userName: userName))
        let staging = EngineSetupRunner.defaultDownloads
        let package = SelfUpdatePackage.live(staging: staging, onOutput: onOutput)
        // No team (an unsigned build) gives `prepare` an empty one, which it refuses before downloading anything.
        let team = CodeIdentity.ownTeamIdentifier() ?? ""
        return HelperAppReplacer(
            owner: plainFolderOwner,
            installedVersion: bundleVersion,
            latest: { running in try await source.latest(running: running) },
            prepare: { offer, running, log throws(SelfUpdateError) -> URL in
                do throws(SetupError) {
                    try EngineSetupRunner.prepareDownloads(staging)
                } catch {
                    throw .cantUpdate(error.message)
                }
                return try await package.prepare(offer, running: running, team: team, log: log)
            },
            swap: { destination, staged, beforeExchange in
                try swapIn(staged, at: destination, owner: 0, group: 0, beforeExchange: beforeExchange)
            })
    }
}
