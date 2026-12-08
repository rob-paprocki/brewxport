import Foundation
import BrewxPortCore

/// Why an update didn't happen. Every case leaves the running app as it was, except, rarely, `swapFailed`:
/// `replaceItemAt` can throw after it exchanged the two apps (ruling R23). The text is what a person reads.
public enum SelfUpdateError: Error, Equatable, Sendable {
    /// The start of a `swapFailed` text, before the system's own error. It doesn't promise the copy is unchanged:
    /// that's true when the swap failed before anything moved, the usual case, but not after a failed exchange.
    public static let swapFailedText = "BrewxPort couldn't be replaced, so your copy is probably unchanged. "

    case network(String)
    case size
    case digest
    case unpack(String)
    case signature(String)
    case notNotarized
    case versionMismatch(String)
    case notNewer
    case cantUpdate(String)
    case swapFailed(String)

    public var message: String {
        switch self {
        case .network(let text), .unpack(let text), .signature(let text), .versionMismatch(let text),
             .cantUpdate(let text), .swapFailed(let text):
            return text
        case .size:
            return "The update was bigger than GitHub said it would be, so BrewxPort stopped it."
        case .digest:
            return "The downloaded update didn't match the checksum GitHub published, so BrewxPort threw it away."
        case .notNotarized:
            return "macOS doesn't accept the downloaded update as a notarized app, so BrewxPort didn't use it."
        case .notNewer:
            return "That release isn't newer than the BrewxPort that's running."
        }
    }
}

/// Downloads a release's zip, checks it, and leaves the verified app in a private staging folder.
///
/// It runs as root (the helper) and as the user (the in-app installer), so everything is checked by what the file
/// is, never by who asked: the zip must match the checksum GitHub published, unpack to exactly one `BrewxPort.app`,
/// pass `codesign` and the Developer ID requirement for the running app's own team, and be accepted by Gatekeeper as
/// notarized. Any failure deletes the work folder.
public struct SelfUpdatePackage: Sendable {
    /// The most a release zip may weigh. Real ones are a few megabytes; this only stops a runaway download.
    public static let maxZipBytes = 200 * 1024 * 1024

    private let download: EngineSetupRunner.Download
    private let run: EngineSetupRunner.Run
    private let staging: URL

    /// `staging` is the folder work happens in: it's created if missing, must be a real folder (not a link) owned by
    /// whoever is running, and is made 0700. Each run works in a fresh folder inside it.
    public init(download: @escaping EngineSetupRunner.Download, run: @escaping EngineSetupRunner.Run, staging: URL) {
        self.download = download
        self.run = run
        self.staging = staging
    }

    /// The real network and process seams Engine Setup uses.
    public static func live(staging: URL, onOutput: @escaping @Sendable (OutputEvent) -> Void) -> SelfUpdatePackage {
        let runner = EngineSetupRunner.live(onOutput: onOutput)
        return SelfUpdatePackage(download: runner.download, run: runner.run, staging: staging)
    }

    /// The verified, staged `BrewxPort.app`. The caller removes the folder around it (the app's grandparent is the
    /// work folder: `app.deletingLastPathComponent().deletingLastPathComponent()`) once it's installed.
    public func prepare(_ offer: SelfUpdateOffer, running: String, team: String,
                        log: @Sendable (String) -> Void) async throws(SelfUpdateError) -> URL {
        let scheme = EcosystemVersion.Scheme.semver
        guard EcosystemVersion.isValid(offer.version, scheme: scheme),
              !EcosystemVersion.isPrerelease(offer.version, scheme: scheme),
              EcosystemVersion.isValid(running, scheme: scheme),
              EcosystemVersion.compare(offer.version, running, scheme: scheme) == .orderedDescending
        else { throw .notNewer }
        guard EngineSetupRunner.isSafeFileName(offer.zip.name) else {
            throw .network("GitHub named the update file something BrewxPort won't save.")
        }
        guard let requirement = CodeIdentity.requirement(identifier: CodeIdentity.appIdentifier, team: team) else {
            throw .signature("BrewxPort can't tell which developer signed it, so it can't check an update.")
        }
        let limit = offer.zip.size > 0 ? offer.zip.size : Self.maxZipBytes
        guard limit <= Self.maxZipBytes else { throw .size }

        try prepareStaging()
        let work = staging.appendingPathComponent(UUID().uuidString)
        guard mkdir(work.path, 0o700) == 0 else {
            throw .cantUpdate("BrewxPort couldn't make a folder for the update: \(String(cString: strerror(errno))).")
        }
        do {
            return try await stage(offer, running: running, requirement: requirement, limit: limit, work: work,
                                   log: log)
        } catch {
            try? FileManager.default.removeItem(at: work)
            throw error
        }
    }

    /// Checks a staged app again just before it's swapped in, since an automatic update may wait a long time in
    /// staging for the window to close (ruling R16), in a caches folder macOS may thin out: its signature must still
    /// seal every file and meet the Developer ID requirement for `team`, and it must still be `version`. A copy changed
    /// or partly removed since fails here, before anything is replaced. Gatekeeper isn't asked again: the notarization
    /// it accepted covers exactly the code the unbroken seal proves unchanged.
    public func recheck(_ app: URL, version: String, team: String) async throws(SelfUpdateError) {
        guard let requirement = CodeIdentity.requirement(identifier: CodeIdentity.appIdentifier, team: team) else {
            throw .signature("BrewxPort can't tell which developer signed it, so it can't check an update.")
        }
        let (code, output) = await run(
            "/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R=\(requirement)", app.path])
        guard code == 0 else {
            throw .signature("The prepared update changed after it was checked. " + Self.tail(output))
        }
        let found = try Self.version(of: app)
        guard found == version else {
            throw .versionMismatch("The prepared update says it is \(found), but it was checked as \(version).")
        }
    }

    // MARK: steps

    private func stage(_ offer: SelfUpdateOffer, running: String, requirement: String, limit: Int, work: URL,
                       log: @Sendable (String) -> Void) async throws(SelfUpdateError) -> URL {
        let zip = work.appendingPathComponent(offer.zip.name)
        log("Downloading BrewxPort \(offer.version)…")
        try await fetch(offer.zip.url, to: zip, limit: limit)
        let size = (try? FileManager.default.attributesOfItem(atPath: zip.path)[.size] as? Int) ?? Int.max
        guard size <= limit else { throw .size }
        log("Checking the download…")
        let digest: String
        do {
            digest = try EngineSetupTrust.sha256(of: zip)
        } catch {
            throw .network("BrewxPort couldn't read the downloaded update.")
        }
        guard digest == offer.zip.sha256 else { throw .digest }

        let unpacked = work.appendingPathComponent("unpacked")
        guard mkdir(unpacked.path, 0o700) == 0 else {
            throw .unpack("BrewxPort couldn't make a folder to unpack the update in.")
        }
        let (dittoCode, dittoOutput) = await run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
        guard dittoCode == 0 else { throw .unpack("The update couldn't be unpacked. " + Self.tail(dittoOutput)) }
        let app = try onlyApp(in: unpacked)

        log("Checking the signature…")
        let (strictCode, strictOutput) = await run(
            "/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R=\(requirement)", app.path])
        guard strictCode == 0 else {
            throw .signature("The update isn't signed by the same developer as this BrewxPort. "
                             + Self.tail(strictOutput))
        }
        let (verifyCode, verifyOutput) = await run(
            "/usr/bin/codesign", ["--verify", "--deep", "--strict", "--verbose=2", app.path])
        guard verifyCode == 0 else {
            throw .signature("The update's signature isn't valid. " + Self.tail(verifyOutput))
        }
        let (spctlCode, spctlOutput) = await run("/usr/sbin/spctl", ["-a", "-vvv", "-t", "exec", app.path])
        guard spctlCode == 0, Self.isNotarized(spctlOutput) else { throw .notNotarized }

        let version = try Self.version(of: app)
        guard version == offer.version else {
            throw .versionMismatch("The update says it is \(version), but the release is \(offer.version).")
        }
        guard EcosystemVersion.compare(version, running, scheme: .semver) == .orderedDescending else { throw .notNewer }
        return app
    }

    /// `file://` is the test feed's zip: copied with the same cap, never downloaded.
    private func fetch(_ url: URL, to zip: URL, limit: Int) async throws(SelfUpdateError) {
        do {
            if url.isFileURL {
                try Self.copy(url, to: zip, limit: limit)
            } else {
                try await download(url, zip, limit)
            }
        } catch let error as SetupError {
            if error == LimitedFileWriter.tooLarge { throw .size }
            throw .network(error.message)
        } catch {
            throw .network("BrewxPort couldn't download the update: \(error.localizedDescription)")
        }
    }

    private static func copy(_ source: URL, to destination: URL, limit: Int) throws {
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        let writer = try LimitedFileWriter(path: destination.path, limit: limit)
        defer { writer.close() }
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            try writer.write([UInt8](chunk))
        }
    }

    /// The unpack folder must hold exactly one entry, `BrewxPort.app`, and it must be a real folder.
    private func onlyApp(in folder: URL) throws(SelfUpdateError) -> URL {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        guard names == ["BrewxPort.app"] else {
            throw .unpack("The update didn't contain exactly one BrewxPort app.")
        }
        let app = folder.appendingPathComponent("BrewxPort.app")
        var info = stat()
        guard lstat(app.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw .unpack("The update's BrewxPort app isn't a plain folder.")
        }
        return app
    }

    private static func version(of app: URL) throws(SelfUpdateError) -> String {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleShortVersionString"] is String
        else { throw .versionMismatch("The update has no readable version.") }
        return BundleFile.appVersion(info)
    }

    /// Gatekeeper's `accepted` line and the Notarized Developer ID source, the same test the installers get.
    static func isNotarized(_ output: String) -> Bool {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let accepted = lines.first.map { $0.hasSuffix(": accepted") } ?? false
        return accepted && lines.contains("source=Notarized Developer ID")
    }

    /// The last few lines of a tool's output, enough to say why without flooding the log.
    private static func tail(_ output: String) -> String {
        let lines = output.split(whereSeparator: \.isNewline).suffix(3)
        return String(lines.joined(separator: " ").prefix(400))
    }

    /// Makes `staging` if it's missing, then insists it's a real folder owned by the caller and 0700. Opened without
    /// following a link and changed through the descriptor, so a path swapped meanwhile can't redirect it.
    private func prepareStaging() throws(SelfUpdateError) {
        if mkdir(staging.path, 0o700) != 0, errno != EEXIST {
            throw .cantUpdate("BrewxPort couldn't make its update folder: \(String(cString: strerror(errno))).")
        }
        let fd = open(staging.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw .cantUpdate("BrewxPort's update folder isn't a plain folder, so it won't use it.") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid() else {
            throw .cantUpdate("BrewxPort's update folder belongs to someone else, so it won't use it.")
        }
        guard fchmod(fd, 0o700) == 0 else { throw .cantUpdate("BrewxPort couldn't lock down its update folder.") }
    }
}
