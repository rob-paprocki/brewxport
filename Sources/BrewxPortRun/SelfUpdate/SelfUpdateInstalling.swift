import Foundation

/// A verified update waiting in the installer's staging folder (ruling R16): the app to swap in and the version it
/// was verified as. Its work folder (`workFolder`) goes with it, swapped in or not.
public struct StagedSelfUpdate: Sendable, Equatable {
    public let version: String
    /// The verified `BrewxPort.app`, at `<work folder>/unpacked/BrewxPort.app`.
    public let app: URL

    public init(version: String, app: URL) {
        self.version = version
        self.app = app
    }

    /// The folder `SelfUpdatePackage.prepare` made for this update.
    public var workFolder: URL { app.deletingLastPathComponent().deletingLastPathComponent() }
}

/// Installs a verified release over the running copy as the person (no helper). A seam so a run step can be tested
/// without touching a real app.
public protocol SelfUpdateInstalling: Sendable {
    /// Downloads, verifies and swaps in `offer` in one go (the person's Update). A failure leaves the running app as
    /// it was, except a swap that threw after the exchange (`SelfUpdateError.swapFailed`, ruling R23). It does not
    /// restart BrewxPort: the caller does that straight after, never later.
    func install(_ offer: SelfUpdateOffer, log: @Sendable (String) -> Void) async throws(SelfUpdateError)
    /// Downloads and verifies `offer` into staging and replaces nothing: an automatic update's first half, which may
    /// go on while the window opens (ruling R16).
    func prepare(_ offer: SelfUpdateOffer, log: @Sendable (String) -> Void) async throws(SelfUpdateError)
        -> StagedSelfUpdate
    /// Swaps in an update `prepare` staged, once it's checked again; the staged copy goes either way. The caller
    /// restarts BrewxPort straight after it worked.
    func swap(_ staged: StagedSelfUpdate, log: @Sendable (String) -> Void) async throws(SelfUpdateError)
    /// Removes a staged update that won't be swapped in.
    func discard(_ staged: StagedSelfUpdate)
}
