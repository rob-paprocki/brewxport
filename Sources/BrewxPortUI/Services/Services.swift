import Foundation
import BrewxPortCore
import BrewxPortRun

public protocol RunExecuting: Sendable {
    /// `verify` answers the run's check steps (`RunStep.verifyInstalled`).
    func run(_ steps: [RunStep], reason: String, verify: @escaping InstalledVerifier) -> AsyncStream<RunEvent>
    func cancel()
}

extension RunExecuting {
    /// A run whose check steps all fail (`RunSession.failClosed`).
    public func run(_ steps: [RunStep], reason: String) -> AsyncStream<RunEvent> {
        run(steps, reason: reason, verify: RunSession.failClosed)
    }
}
extension RunSession: RunExecuting {}

public protocol HelperManaging: Sendable {
    /// Read-only: the approval polls, coming back to the app, and a standard account's launch and Check again.
    func refresh() async -> HelperState
    /// Registers a helper that isn't registered and restarts one of another version, and never unregisters (ruling
    /// R20): launch, every run that uses the helper, and an administrator's Check again.
    func ensureRegistered() async -> HelperState
    /// Unregisters and registers again: only the person's "Reinstall helper".
    func reinstall() async -> HelperState
    func openLoginItems()
    /// Set when a run with BrewxPort's own update launches, cleared when it ends without a swap: a check waiting on
    /// the helper stops connecting meanwhile (ruling R21). Synchronous, so it's in place before the first step runs.
    func setSelfUpdateUnderway(_ underway: Bool)
}
extension HelperRegistration: HelperManaging {}

public protocol PackageQuerying: Sendable {
    func presentEngines() async -> [EngineID: EngineStatus]
    func stream(_ query: CatalogQuery) -> AsyncStream<EngineOutcome>
    func info(_ ref: PackageRef) async throws -> PackageDetails
    /// Homebrew's third-party taps; `[]` when Homebrew is missing.
    func installedTaps() async throws -> [String]
    /// Brings the engines' package data up to date (Homebrew's `brew update`) before an update check reads what's
    /// outdated. True when at least one engine's refresh ran, whatever its exit code; false when none could start or
    /// none has one, and the check then reads the lists as it would have without it. Never throws: a check goes on
    /// with the data it has.
    func updatePackageData() async -> Bool
}

extension PackageQuerying {
    public func installedTaps() async throws -> [String] { [] }
    public func updatePackageData() async -> Bool { false }
}

extension PackageCatalog: PackageQuerying {}

/// Looks for a newer BrewxPort: the offer when there is one, nil when `running` is the latest. Throws when it couldn't
/// tell (no network, an answer it couldn't read).
public protocol SelfUpdateChecking: Sendable {
    func latest(running: String) async throws -> SelfUpdateOffer?
}

extension SelfUpdateSource: SelfUpdateChecking {}

/// Everything the UI needs from the outside world. Live, demo and test copies differ only here.
public struct Services: Sendable {
    public let engines: [any Engine]
    public let catalog: any PackageQuerying
    /// Nil: this copy can't run anything (`setupProblem` says why).
    public let executor: (any RunExecuting)?
    /// Nil in demo mode and when unsigned.
    public let helper: (any HelperManaging)?
    public let passwords: PromptPasswordProvider
    public let isAdministrator: AdminCheck
    public let store: any KeyValueStoring
    public let path: any PathResolving
    /// Live: FileManager. Demo: the fixture inventory read at launch.
    public let fileExists: @Sendable (String) -> Bool
    public let host: Arch
    /// The Mac's chip and macOS version, for package-manager setup. Tests pin it.
    public let hostInfo: HostInfo
    /// Whether the Command Line Tools are installed. Live: the marker file. Tests pin it.
    public let cltPresent: @Sendable () -> Bool
    public let receipts: any InstallerReceiptReading
    public let setupProblem: String?
    public let isDemo: Bool
    /// Times the background checks. Demo: never fires.
    public let scheduler: any BackgroundScheduling
    /// macOS notifications. Demo: grants and keeps posts, shows nothing.
    public let notifier: any UpdateNotifying
    /// Open BrewxPort at login. Demo: remembers the choice, registers nothing.
    public let loginItem: any LoginItemControlling
    /// Screen lock, recent input, battery and Low Power Mode. Demo: at the Mac, on power.
    public let conditions: any SystemConditions
    /// The move preview's "Add to PATH". Defaults to copy-only, which never writes.
    public let shellPath: ShellPathEditor
    /// Opens BrewxPort again once it has quit, after a run that updated it. Nil in the demo and in tests, so they
    /// never quit or spawn anything.
    public let relauncher: (any Relaunching)?
    /// Asks GitHub for a newer BrewxPort. Nil wherever `canSelfUpdate` is false, the demo included.
    public let selfUpdates: (any SelfUpdateChecking)?
    /// Where the running copy can be updated from. Read each time an offer comes in: the copy may have been moved
    /// since the last one.
    public let selfUpdateLocation: @Sendable () -> SelfUpdateLocation
    /// BrewxPort may look for and install its own updates (`selfUpdateAllowed`). Never in the demo, on a development
    /// Mac, or in a build that isn't signed with its team's Developer ID.
    public let canSelfUpdate: Bool
    /// The installer the run's update step uses, for an automatic update to download and verify ahead, outside any
    /// run (ruling R16). Nil wherever `canSelfUpdate` is false.
    public let selfUpdateInstaller: (any SelfUpdateInstalling)?

    /// The defaults fail closed: a copy built without saying otherwise never looks for or installs its own update.
    public init(
        engines: [any Engine], catalog: any PackageQuerying, executor: (any RunExecuting)?,
        helper: (any HelperManaging)?, passwords: PromptPasswordProvider, isAdministrator: @escaping AdminCheck,
        store: any KeyValueStoring, path: any PathResolving, fileExists: @escaping @Sendable (String) -> Bool,
        host: Arch, hostInfo: HostInfo, cltPresent: @escaping @Sendable () -> Bool,
        receipts: any InstallerReceiptReading, setupProblem: String?, isDemo: Bool,
        scheduler: any BackgroundScheduling, notifier: any UpdateNotifying, loginItem: any LoginItemControlling,
        conditions: any SystemConditions, shellPath: ShellPathEditor? = nil, relauncher: (any Relaunching)? = nil,
        selfUpdates: (any SelfUpdateChecking)? = nil,
        selfUpdateLocation: @escaping @Sendable () -> SelfUpdateLocation = { .cantUpdate(reason: "") },
        canSelfUpdate: Bool = false, selfUpdateInstaller: (any SelfUpdateInstalling)? = nil
    ) {
        self.relauncher = relauncher
        self.selfUpdates = selfUpdates
        self.selfUpdateLocation = selfUpdateLocation
        self.canSelfUpdate = canSelfUpdate
        self.selfUpdateInstaller = selfUpdateInstaller
        self.engines = engines
        self.catalog = catalog
        self.executor = executor
        self.helper = helper
        self.passwords = passwords
        self.isAdministrator = isAdministrator
        self.store = store
        self.path = path
        self.fileExists = fileExists
        self.host = host
        self.hostInfo = hostInfo
        self.cltPresent = cltPresent
        self.receipts = receipts
        self.setupProblem = setupProblem
        self.isDemo = isDemo
        self.scheduler = scheduler
        self.notifier = notifier
        self.loginItem = loginItem
        self.conditions = conditions
        self.shellPath = shellPath ?? .copyOnly
    }
}

extension Services {
    /// Ruling R12: whether this copy may look for and install its own updates. Never in the demo or on a development
    /// Mac, and only when the running app's own signature satisfies BrewxPort's Developer ID requirement for its team
    /// (`CodeIdentity.requirement`), so an Apple Development build never replaces itself with a release. `satisfies`
    /// checks this process's signature against a requirement (`CodeIdentity.selfSatisfies` in the app); it's a seam,
    /// so tests don't depend on how the test runner is signed.
    public static func selfUpdateAllowed(isDemo: Bool, developmentMac: Bool, team: String?,
                                         satisfies: (String) -> Bool) -> Bool {
        guard !isDemo, !developmentMac, let team,
              let requirement = CodeIdentity.requirement(identifier: CodeIdentity.appIdentifier, team: team)
        else { return false }
        return satisfies(requirement)
    }
}
