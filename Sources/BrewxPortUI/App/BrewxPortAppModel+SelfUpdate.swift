import Foundation
import BrewxPortCore
import BrewxPortRun

/// A newer BrewxPort the last check found.
public enum SelfUpdateState: Equatable, Sendable {
    /// The release, and where this copy updates from (`cantUpdate` says why it can't).
    case available(SelfUpdateOffer, SelfUpdateLocation)
}

/// What Check for BrewxPort Updates… found.
public enum SelfUpdateCheckResult: Equatable, Sendable {
    /// This copy is the latest.
    case upToDate
    case available(SelfUpdateOffer, SelfUpdateLocation)
    /// GitHub couldn't be asked, or its answer couldn't be read.
    case failed(String)
    /// This copy never updates itself (the demo, or a build that isn't BrewxPort's signed release).
    case unavailable(String)
}

extension BrewxPortAppModel {
    /// BrewxPort > Check for BrewxPort Updates… is on except during a run, when an Update from its answer couldn't
    /// start anyway. Whether an update is already known, or checks are off in Settings, doesn't matter.
    public var canCheckForBrewxPortUpdates: Bool { !run.isRunning }

    /// Takes the version BrewxPort was just updated to out of the store, for the one-time note on Updates. Taking it
    /// is what makes it once: the next launch finds nothing.
    func loadUpdatedNote() {
        guard let data = services.store.data(forKey: LaunchMode.updatedToVersionKey),
              let version = String(data: data, encoding: .utf8), !version.isEmpty else { return }
        services.store.set(nil, forKey: LaunchMode.updatedToVersionKey)
        updatedNote = SelfUpdateCopy.updatedNote(version)
    }

    public func dismissUpdatedNote() { updatedNote = nil }

    /// The menu bar badge: the Updates rows the sidebar counts, and BrewxPort's own update when there's one, wherever
    /// the copy runs from. One that can't update in place still has something for the person to do (move it to
    /// Applications), and the Updates page says what.
    public var badgeCount: Int { updates.badgeCount + (selfUpdate == nil ? 0 : 1) }

    /// BrewxPort > Check for BrewxPort Updates…: asks GitHub now, whatever Settings > Check for updates says, and keeps
    /// the answer for the Updates page and the menu bar. It only looks: nothing installs by itself from here. A
    /// version found this way counts as told, since the person sees the answer, so no notification repeats it.
    public func checkForBrewxPortUpdates() async -> SelfUpdateCheckResult {
        let result = await Self.lookForSelfUpdate(services, running: runningVersion)
        keepSelfUpdate(result)
        if case .available(let offer, _) = result { background.selfUpdateTold(offer.version) }
        return result
    }

    /// Asks the checker for an update to `running`. Static, so a background check's wait for GitHub never holds the
    /// model. Never asks in a copy that can't update itself.
    nonisolated static func lookForSelfUpdate(_ services: Services, running: String) async -> SelfUpdateCheckResult {
        guard services.canSelfUpdate, let checker = services.selfUpdates else {
            return .unavailable(SelfUpdateCopy.cantUpdateItself)
        }
        do {
            guard let offer = try await checker.latest(running: running) else { return .upToDate }
            return .available(offer, services.selfUpdateLocation())
        } catch {
            ModelLog.error("BrewxPort couldn't check for its own update: \(String(describing: error))")
            return .failed(SelfUpdateCopy.checkFailed)
        }
    }

    /// The latest answer replaces the last one. A failed check keeps what the last one found.
    func keepSelfUpdate(_ result: SelfUpdateCheckResult) {
        switch result {
        case .available(let offer, let location): selfUpdate = .available(offer, location)
        case .upToDate, .unavailable: selfUpdate = nil
        case .failed: break
        }
    }

    /// The person's Update for BrewxPort itself: a run of its own, started at once unless a run is going or being
    /// prepared, or the person has a sheet up or is exporting. Whether the window is open doesn't matter: they asked.
    /// A root-owned copy needs the password, so the window comes forward for its sheet. A copy that can't update in
    /// place, or one that never updates itself, starts nothing. True when the run started.
    @discardableResult
    public func updateBrewxPort() -> Bool {
        guard services.canSelfUpdate, case .available(let offer, let location)? = selfUpdate,
              canRun, !busy, !modalUp, !exporting else { return false }
        let systemOwned: Bool
        switch location {
        case .userOwned: systemOwned = false
        case .systemOwned: systemOwned = true
        case .cantUpdate: return false
        }
        if systemOwned { openMainWindow?() }
        return installRequests([], origin: .user, selfUpdate: SelfUpdateStep(offer: offer, systemOwned: systemOwned))
    }
}
