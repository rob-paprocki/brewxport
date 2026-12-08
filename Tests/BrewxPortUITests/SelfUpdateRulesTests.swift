import Testing
import Foundation
import BrewxPortCore
import BrewxPortRun
@testable import BrewxPortUI

/// BrewxPort's own update: every check asks for it, and "When updates are found" decides when and how it installs.
@MainActor @Suite struct SelfUpdateRulesTests {
    typealias F = AppFixtures
    typealias B = BackgroundUpdaterTests

    static let app = AppFixtures.selfUpdateApp
    static let offer = PlanFixtures.offer
    static let newer = SelfUpdateOffer(
        version: "0.9.1",
        zip: ReleaseAsset(name: "BrewxPort-0.9.1.zip", url: URL(string: "https://example.invalid/BrewxPort-0.9.1.zip")!,
                          sha256: String(repeating: "b", count: 64), size: 10),
        releasePage: URL(string: "https://example.invalid/release-0.9.1")!)
    static let userOwned = SelfUpdateLocation.userOwned(app)
    static let systemOwned = SelfUpdateLocation.systemOwned(app)
    static let stuck = SelfUpdateLocation.cantUpdate(
        reason: "Move BrewxPort to your Applications folder, then open it from there to update it.")
    static let restartNote = " BrewxPort restarts when it's done."

    static func step(systemOwned: Bool, _ offer: SelfUpdateOffer = offer) -> RunStep {
        RunStep.selfUpdate(offer, systemOwned: systemOwned)
    }

    /// An automatic update of the person's own copy: the swap of what was prepared ahead (ruling R16).
    static func swapStep(_ offer: SelfUpdateOffer = offer) -> RunStep {
        RunStep.selfUpdate(offer, systemOwned: false, staged: FakeSelfUpdateInstaller.staged(offer.version))
    }

    let wget = B.package(.homebrew, .formula, "wget")
    let curl = B.package(.macports, .port, "curl")

    /// The model and the fakes behind it.
    @MainActor struct Harness {
        let model: BrewxPortAppModel
        let catalog: FakeCatalog
        let executor: FakeRunExecutor
        let notifier: FakeNotifier
        let checker: FakeSelfUpdates
        let installer: FakeSelfUpdateInstaller
        let store: MemoryStore
        /// The window coming up: `openMainWindow`, or a `presentForPassword` that worked.
        let windowOpens: B.Counter
        let presenter: B.Presenter

        var background: BackgroundUpdater { model.background }
        /// "BrewxPort … is ready" posts.
        var told: [FakeNotifier.Post] { notifier.posts.filter { $0.id == BackgroundUpdater.selfUpdateID } }
        /// Posts after automatic runs.
        var summaries: [FakeNotifier.Post] { notifier.posts.filter { $0.target == .runLog } }
        /// The steps of every run that carried BrewxPort's update.
        var selfUpdateRuns: [[RunStep]] {
            executor.runs.map(\.steps).filter { $0.contains { $0.selfUpdate != nil } }
        }
    }

    /// A live-mode model with a helper whose Updates page holds `packages`, a checker offering `offer` to the running
    /// 0.8.3, and runs that hang until the test ends them. It never quits.
    func harness(_ packages: [Package] = [], mode: AutoUpdateMode = .notify, location: SelfUpdateLocation = userOwned,
                 offer: SelfUpdateOffer? = offer, canSelfUpdate: Bool = true, isDemo: Bool = false,
                 isAdministrator: Bool? = true, store: MemoryStore = MemoryStore(),
                 conditions: FakeConditions = FakeConditions(), relauncher: FakeRelauncher? = nil) async -> Harness {
        let executor = FakeRunExecutor(events: [], hang: true)
        let notifier = FakeNotifier()
        let checker = FakeSelfUpdates(offer: offer)
        let installer = FakeSelfUpdateInstaller()
        let catalog = FakeCatalog()
        let services = F.services(catalog: catalog, executor: executor, helper: FakeHelperManager(), isDemo: isDemo,
                                  isAdministrator: isAdministrator, store: store, notifier: notifier,
                                  conditions: conditions, relauncher: relauncher, selfUpdates: checker,
                                  selfUpdateLocation: location, canSelfUpdate: canSelfUpdate,
                                  selfUpdateInstaller: installer)
        let model = await F.updatesModel(packages, catalog: catalog, services: services)
        let opens = B.Counter()
        let presenter = B.Presenter()
        model.openMainWindow = { opens.count += 1 }
        model.presentForPassword = {
            presenter.count += 1
            if presenter.allowed { opens.count += 1 }
            return presenter.allowed
        }
        model.runningVersion = "0.8.3"
        model.appBundle = Self.app
        // Never this Mac's own /Applications.
        model.installedAppVersion = { _ in nil }
        model.terminate = { _ in }
        model.quitNoticePause = { _ in }
        model.background.settings.mode = mode
        model.background.now = { B.start }
        model.background.userPollInterval = .milliseconds(10)
        model.background.selfUpdateSettle = .milliseconds(10)
        return Harness(model: model, catalog: catalog, executor: executor, notifier: notifier, checker: checker,
                       installer: installer, store: store, windowOpens: opens, presenter: presenter)
    }

    /// Lets observation callbacks and polls run, for the checks that something did not happen.
    func settle() async { try? await Task.sleep(for: .milliseconds(50)) }

    // MARK: Notify me

    @Test func notifyMeOnlyNotifies() async throws {
        let h = await harness([wget])
        await h.background.checkNow()
        #expect(h.checker.asked == ["0.8.3"])
        #expect(h.model.selfUpdate == .available(Self.offer, Self.userOwned))
        #expect(h.told == [FakeNotifier.Post(id: BackgroundUpdater.selfUpdateID, title: "BrewxPort 0.9.0 is ready",
                                             body: "Updating it restarts BrewxPort.", target: .updates)])
        // The packages' own notice is as it was.
        #expect(h.notifier.posts.filter { $0.id == BackgroundUpdater.availableID }.map(\.title)
                == ["1 update available"])
        // Window closed, nothing running: still nothing starts by itself.
        await settle()
        #expect(h.executor.runs.isEmpty)
        #expect(!h.model.run.isRunning)
    }

    @Test func notifiesOncePerVersion() async throws {
        let store = MemoryStore()
        let h = await harness(store: store)
        await h.background.checkNow()
        await h.background.checkNow()
        #expect(h.checker.asked.count == 2)
        #expect(h.told.map(\.title) == ["BrewxPort 0.9.0 is ready"])
        #expect(store.data(forKey: BackgroundUpdater.notifiedSelfUpdateKey) == Data("0.9.0".utf8))
        // A newer version is told, once.
        h.checker.offer = Self.newer
        await h.background.checkNow()
        await h.background.checkNow()
        #expect(h.told.map(\.title) == ["BrewxPort 0.9.0 is ready", "BrewxPort 0.9.1 is ready"])
        #expect(h.told.allSatisfy { $0.id == BackgroundUpdater.selfUpdateID && $0.target == .updates })
        // After a relaunch the version told stays told.
        let again = await harness(offer: Self.newer, store: store)
        await again.background.checkNow()
        #expect(again.model.selfUpdate == .available(Self.newer, Self.userOwned))
        #expect(again.told.isEmpty)
        // With notifications off it's recorded as told and not posted, so turning them on doesn't replay it.
        let quiet = await harness()
        quiet.background.settings.notificationsOn = false
        await quiet.background.checkNow()
        #expect(quiet.told.isEmpty)
        quiet.background.settings.notificationsOn = true
        await quiet.background.checkNow()
        #expect(quiet.told.isEmpty)
    }

    // MARK: A copy the person owns, updated by itself

    @Test func autoUpdateWaitsForWindowSettingsAndRuns() async throws {
        let relauncher = FakeRelauncher()
        let h = await harness(mode: .passwordFree, relauncher: relauncher)
        h.model.mainWindowShowing = true
        await h.background.checkNow()
        #expect(h.model.selfUpdate == .available(Self.offer, Self.userOwned))
        // It's being handled, so it isn't told as waiting for the person.
        #expect(h.told.isEmpty)
        await settle()
        #expect(h.executor.runs.isEmpty)
        // The window closes, but Settings is open.
        h.model.settingsWindowShowing = true
        h.model.mainWindowShowing = false
        await settle()
        #expect(h.executor.runs.isEmpty)
        // Settings closes while a sheet is up.
        h.model.showingOpenPanel = true
        h.model.settingsWindowShowing = false
        await settle()
        #expect(h.executor.runs.isEmpty)
        // The person starts a run, then the sheet goes: the run is going.
        #expect(h.model.start(ActionPlan(steps: [PlanFixtures.formula()], problems: [], notes: [], reason: "x")))
        h.model.showingOpenPanel = false
        await settle()
        #expect(h.executor.runs.count == 1)
        // The run ends and nothing else is in the way: BrewxPort's update runs on its own, in the background.
        h.executor.finish([.started(0), .finished(0, 0), .done])
        try #require(await waitUntil { h.executor.runs.count == 2 })
        #expect(h.executor.runs[1].steps == [Self.swapStep()])
        #expect(h.model.lastRunOrigin == .background)
        #expect(h.background.state == .updating(runNumber: h.model.run.runNumber))
        // It worked: BrewxPort restarts without its window, which was closed.
        h.executor.finish([.started(0), .finished(0, 0), .done])
        #expect(await waitUntil { relauncher.calls.count == 1 })
        #expect(relauncher.calls.map(\.openWindow) == [false])
        #expect(h.windowOpens.count == 0)
    }

    /// The person closed the window during their own run: when it ends the app brings the window back, and the window
    /// says it's showing a moment later. BrewxPort's update doesn't start in between.
    @Test func autoUpdateWaitsForTheWindowThatComesBackAfterThePersonsRun() async throws {
        let h = await harness(mode: .passwordFree)
        h.background.selfUpdateSettle = .milliseconds(200)
        h.model.mainWindowShowing = true
        await h.background.checkNow()
        #expect(h.model.start(ActionPlan(steps: [PlanFixtures.formula()], problems: [], notes: [], reason: "x")))
        h.model.mainWindowShowing = false
        // As the app does after the person's run.
        let model = h.model
        model.addRunEndedObserver {
            guard model.reopensWindowAfterRun else { return }
            Task { model.mainWindowShowing = true }
        }
        h.executor.finish([.started(0), .finished(0, 0), .done])
        #expect(await waitUntil { model.mainWindowShowing })
        try? await Task.sleep(for: .milliseconds(400))
        #expect(h.executor.runs.count == 1)
        // The person closes it: now it goes.
        model.mainWindowShowing = false
        try #require(await waitUntil { h.executor.runs.count == 2 })
        #expect(h.executor.runs[1].steps == [Self.swapStep()])
    }

    /// Ruling R24: Check for BrewxPort Updates…'s answer is an alert like any other: BrewxPort's own update waits while
    /// it's up, and goes once it's gone.
    @Test func autoUpdateWaitsForTheCheckForUpdatesAlert() async throws {
        let h = await harness(mode: .passwordFree)
        h.model.mainWindowShowing = true
        await h.background.checkNow()
        // The alert is app-modal, so it can stay up after the window closes.
        h.model.showingSelfUpdateCheckAlert = true
        h.model.mainWindowShowing = false
        await settle()
        #expect(h.model.modalUp)
        #expect(h.installer.prepared.isEmpty)
        #expect(h.executor.runs.isEmpty)
        h.model.showingSelfUpdateCheckAlert = false
        #expect(await waitUntil { h.installer.prepared == ["0.9.0"] })
    }

    /// Ruling R24: the way must stay clear for `selfUpdateSettle` from the last moment it cleared. The window closes,
    /// opens and closes again within the settle: the update's first half starts a full settle after the last close,
    /// not after the first.
    @Test func settleCountsFromTheLastTimeTheWayCleared() async throws {
        let h = await harness(mode: .passwordFree)
        let settleTime = Duration.milliseconds(500)
        h.background.selfUpdateSettle = settleTime
        h.model.mainWindowShowing = true
        await h.background.checkNow()
        await settle()
        #expect(h.installer.prepared.isEmpty)
        let clock = ContinuousClock()
        h.model.mainWindowShowing = false
        try? await Task.sleep(for: .milliseconds(100))
        h.model.mainWindowShowing = true
        try? await Task.sleep(for: .milliseconds(100))
        h.model.mainWindowShowing = false
        let lastClear = clock.now
        try #require(await waitUntil { !h.installer.prepared.isEmpty })
        let waited = clock.now - lastClear
        #expect(waited >= settleTime, "started \(waited) after the last close")
        #expect(h.installer.prepared == ["0.9.0"])
    }

    @Test func autoUpdateStartsOnce() async throws {
        let h = await harness(mode: .everything)
        await h.background.checkNow()
        try #require(await waitUntil { h.executor.runs.count == 1 })
        #expect(h.executor.runs[0].steps == [Self.swapStep()])
        // While it goes, the window and Settings open and close, and a check comes.
        h.model.mainWindowShowing = true
        h.model.mainWindowShowing = false
        h.model.settingsWindowShowing = true
        h.model.settingsWindowShowing = false
        let check = Task { await h.background.checkNow() }
        // It fails: BrewxPort carries on, the failure is told (its window was closed), and nothing starts it again.
        h.executor.finish([.started(0), .finished(0, 1), .done])
        await check.value
        await settle()
        #expect(h.executor.runs.count == 1)
        #expect(h.summaries.map(\.title) == ["Updates failed: BrewxPort"])
        h.model.mainWindowShowing = true
        h.model.mainWindowShowing = false
        await h.background.checkNow()
        await settle()
        #expect(h.executor.runs.count == 1)
        #expect(h.installer.prepared == ["0.9.0"])
        // From now on it waits for the person, like any update that does: told once, and their click still works.
        #expect(h.told.map(\.title) == ["BrewxPort 0.9.0 is ready"])
        #expect(h.model.updateBrewxPort())
        try #require(await waitUntil { h.executor.runs.count == 2 })
        #expect(h.executor.runs[1].steps == [Self.step(systemOwned: false)])
    }

    // MARK: Ruling R16: prepared while idle, swapped in only when idle again

    @Test func windowOrSettingsOpenedDuringPreparationHoldTheSwap() async throws {
        let relauncher = FakeRelauncher()
        let h = await harness(mode: .passwordFree, relauncher: relauncher)
        let gate = Gate()
        h.installer.gate = gate
        await h.background.checkNow()
        // Idle: it's downloaded and verified ahead, outside any run.
        #expect(await waitUntil { gate.waiting == 1 })
        #expect(h.installer.prepared == ["0.9.0"])
        try #require(h.executor.runs.isEmpty)
        #expect(!h.model.run.isRunning)
        #expect(h.told.isEmpty)
        // The person opens the window and Settings while it downloads; it finishes.
        h.model.mainWindowShowing = true
        h.model.settingsWindowShowing = true
        gate.release()
        await settle()
        // Nothing is swapped and BrewxPort doesn't restart under them.
        try #require(h.executor.runs.isEmpty)
        #expect(relauncher.calls.isEmpty)
        h.model.mainWindowShowing = false
        await settle()
        try #require(h.executor.runs.isEmpty)
        // Settings closes during the person's own run: still not idle.
        #expect(h.model.start(ActionPlan(steps: [PlanFixtures.formula()], problems: [], notes: [], reason: "x")))
        h.model.settingsWindowShowing = false
        await settle()
        #expect(h.executor.runs.count == 1)
        // Idle again: the prepared copy is swapped in, as a background run, and BrewxPort restarts without its window.
        h.executor.finish([.started(0), .finished(0, 0), .done])
        try #require(await waitUntil { h.executor.runs.count == 2 })
        #expect(h.executor.runs[1].steps == [Self.swapStep()])
        #expect(h.model.lastRunOrigin == .background)
        #expect(h.installer.prepared == ["0.9.0"])
        h.executor.finish([.started(0), .finished(0, 0), .done])
        #expect(await waitUntil { relauncher.calls.count == 1 })
        #expect(relauncher.calls.map(\.openWindow) == [false])
    }

    @Test func preparationFailureStagesAndRestartsNothing() async throws {
        let relauncher = FakeRelauncher()
        let h = await harness(mode: .passwordFree, relauncher: relauncher)
        h.installer.error = .digest
        await h.background.checkNow()
        #expect(await waitUntil { h.installer.prepared.count == 1 })
        await settle()
        try #require(h.executor.runs.isEmpty)
        #expect(relauncher.calls.isEmpty)
        #expect(h.installer.discarded.isEmpty)
        // It waits for the person now, told once, and isn't prepared again by itself.
        #expect(h.told.map(\.title) == ["BrewxPort 0.9.0 is ready"])
        await h.background.checkNow()
        await settle()
        #expect(h.installer.prepared.count == 1)
        #expect(h.told.count == 1)
        try #require(h.executor.runs.isEmpty)
        // The person's Update downloads, verifies and swaps in one step.
        #expect(h.model.updateBrewxPort())
        try #require(await waitUntil { h.executor.runs.count == 1 })
        #expect(h.executor.runs[0].steps == [Self.step(systemOwned: false)])
    }

    @Test func newerOfferReplacesAStaleStagedCopy() async throws {
        let h = await harness(mode: .passwordFree)
        let gate = Gate()
        h.installer.gate = gate
        await h.background.checkNow()
        #expect(await waitUntil { gate.waiting == 1 })
        // Prepared, then the window opens: 0.9.0 waits, staged.
        h.model.mainWindowShowing = true
        gate.release()
        await settle()
        try #require(h.executor.runs.isEmpty)
        #expect(h.installer.discarded.isEmpty)
        // A check finds 0.9.1: the staged 0.9.0 goes.
        h.installer.gate = nil
        h.checker.offer = Self.newer
        await h.background.checkNow()
        #expect(h.installer.discarded == [FakeSelfUpdateInstaller.staged("0.9.0")])
        await settle()
        try #require(h.executor.runs.isEmpty)
        // The window closes: 0.9.1 is prepared and swapped in.
        h.model.mainWindowShowing = false
        try #require(await waitUntil { h.executor.runs.count == 1 })
        #expect(h.installer.prepared == ["0.9.0", "0.9.1"])
        #expect(h.executor.runs[0].steps == [Self.swapStep(Self.newer)])

        // A newer release found while one is being prepared: what that preparation staged goes, unused.
        let during = await harness(mode: .passwordFree)
        let held = Gate()
        during.installer.gate = held
        await during.background.checkNow()
        #expect(await waitUntil { held.waiting == 1 })
        during.installer.gate = nil
        during.checker.offer = Self.newer
        await during.background.checkNow()
        held.release()
        try #require(await waitUntil { during.executor.runs.count == 1 })
        #expect(during.installer.prepared == ["0.9.0", "0.9.1"])
        #expect(during.installer.discarded == [FakeSelfUpdateInstaller.staged("0.9.0")])
        #expect(during.executor.runs[0].steps == [Self.swapStep(Self.newer)])
    }

    /// A staged copy never outlives a restart: the person's own Update, while one waited for the window to close,
    /// restarts BrewxPort, and the staged copy goes first.
    @Test func restartDiscardsAStagedCopy() async throws {
        let relauncher = FakeRelauncher()
        let h = await harness(mode: .passwordFree, relauncher: relauncher)
        let gate = Gate()
        h.installer.gate = gate
        await h.background.checkNow()
        #expect(await waitUntil { gate.waiting == 1 })
        h.model.mainWindowShowing = true
        gate.release()
        await settle()
        try #require(h.executor.runs.isEmpty)
        #expect(h.model.updateBrewxPort())
        try #require(await waitUntil { h.executor.runs.count == 1 })
        #expect(h.executor.runs[0].steps == [Self.step(systemOwned: false)])
        h.executor.finish([.started(0), .finished(0, 0), .done])
        #expect(await waitUntil { relauncher.calls.count == 1 })
        #expect(h.installer.discarded == [FakeSelfUpdateInstaller.staged("0.9.0")])
    }

    /// Ruling R13: BrewxPort's own run comes after the check's package runs, the password part included, so its
    /// restart never cuts one off.
    @Test func userOwnedUpdateWaitsForThePackageRunsAndThePasswordPart() async throws {
        let h = await harness([wget, curl], mode: .everything)
        await h.background.checkNow()
        try #require(await waitUntil { h.executor.runs.count == 1 })
        #expect(h.executor.runs[0].steps.allSatisfy { $0.selfUpdate == nil })
        h.catalog.script(.outdated, .homebrew, packages: [])
        B.succeed(h.executor, run: 0)
        // The free part ended: the password part comes next, not BrewxPort's update.
        try #require(await waitUntil { h.executor.runs.count == 2 })
        #expect(h.executor.runs[1].steps.allSatisfy { $0.selfUpdate == nil && $0.engine == .macports })
        h.catalog.script(.outdated, .macports, packages: [])
        B.succeed(h.executor, run: 1)
        // Nothing left to run or answer: BrewxPort's update goes, as its own background run.
        try #require(await waitUntil { h.executor.runs.count == 3 })
        #expect(h.executor.runs[2].steps == [Self.swapStep()])
        #expect(h.model.lastRunOrigin == .background)

        // The person is away, so the password part waits for them, and so does BrewxPort's update.
        let conditions = FakeConditions()
        conditions.idleSeconds = 900
        let away = await harness([curl], mode: .everything, conditions: conditions)
        await away.background.checkNow()
        #expect(await waitUntil { away.background.state == .waitingForUser(count: 1) })
        await settle()
        #expect(away.executor.runs.isEmpty)
        // The wait is dropped (the setting changed): BrewxPort's update can go.
        away.background.settings.mode = .passwordFree
        try #require(await waitUntil { away.executor.runs.count == 1 })
        #expect(away.executor.runs[0].steps == [Self.swapStep()])
    }

    // MARK: A root-owned copy (the pkg's)

    @Test func systemOwnedIsLastInThePasswordRun() async throws {
        let h = await harness([wget, curl], mode: .everything, location: Self.systemOwned)
        await h.background.checkNow()
        // The password-free part runs first, in the background, without BrewxPort.
        try #require(await waitUntil { h.executor.runs.count == 1 })
        #expect(h.executor.runs[0].steps.allSatisfy { $0.selfUpdate == nil })
        #expect(h.model.lastRunOrigin == .background)
        // It goes with the password part, so it isn't told as waiting.
        #expect(h.told.isEmpty)
        h.catalog.script(.outdated, .homebrew, packages: [])
        B.succeed(h.executor, run: 0)
        // The person is at the Mac: MacPorts' update, then BrewxPort's, last, in one password run whose sheet says
        // BrewxPort restarts.
        try #require(await waitUntil { h.executor.runs.count == 2 })
        let steps = h.executor.runs[1].steps
        #expect(steps.last == Self.step(systemOwned: true))
        #expect(steps.dropLast().allSatisfy { $0.selfUpdate == nil && $0.engine == .macports })
        #expect(steps.contains { $0.refs.contains(curl.id) })
        #expect(h.executor.runs[1].reason.hasSuffix(Self.restartNote))
        #expect(h.model.lastRunOrigin == .user)
        #expect(h.windowOpens.count == 1)
        #expect(h.told.isEmpty)
    }

    @Test func systemOwnedAloneMakesItsOwnPasswordRun() async throws {
        let h = await harness([wget], mode: .everything, location: Self.systemOwned)
        await h.background.checkNow()
        try #require(await waitUntil { h.executor.runs.count == 1 })
        #expect(h.executor.runs[0].steps.allSatisfy { $0.selfUpdate == nil })
        h.catalog.script(.outdated, .homebrew, packages: [])
        B.succeed(h.executor, run: 0)
        // Nothing else needs the password: BrewxPort's update is a password run of its own, the person's.
        try #require(await waitUntil { h.executor.runs.count == 2 })
        #expect(h.executor.runs[1].steps == [Self.step(systemOwned: true)])
        #expect(h.executor.runs[1].reason == SelfUpdateCopy.passwordReason + Self.restartNote)
        #expect(h.model.lastRunOrigin == .user)
        #expect(h.windowOpens.count == 1)
        #expect(h.told.isEmpty)
        // It fails: the summary says so (no "Updated 0").
        h.executor.finish([.started(0), .finished(0, 1), .done])
        #expect(await waitUntil { h.summaries.count == 2 })
        #expect(h.summaries.map(\.title) == ["Updated 1", "Updates failed: BrewxPort"])

        // With no package updates at all, and BrewxPort can't be made the active app: the password notice counts
        // BrewxPort, so the run doesn't wait for a click nobody was asked for.
        let alone = await harness(mode: .everything, location: Self.systemOwned)
        alone.presenter.allowed = false
        await alone.background.checkNow()
        let asks = { alone.notifier.posts.filter { $0.id == BackgroundUpdater.passwordID } }
        #expect(await waitUntil { asks().count == 1 })
        #expect(asks() == [FakeNotifier.Post(id: BackgroundUpdater.passwordID, title: "1 update needs your password",
                                             body: "BrewxPort", target: .updates)])
        #expect(alone.background.state == .waitingForUser(count: 1))
        #expect(alone.executor.runs.isEmpty)
        // The click starts it.
        alone.notifier.click(.updates)
        try #require(await waitUntil { alone.executor.runs.count == 1 })
        #expect(alone.executor.runs[0].steps == [Self.step(systemOwned: true)])
    }

    @Test func passwordFreeModeOnlyShowsSystemOwned() async throws {
        let h = await harness([wget], mode: .passwordFree, location: Self.systemOwned)
        await h.background.checkNow()
        try #require(await waitUntil { h.executor.runs.count == 1 })
        #expect(h.executor.runs[0].steps.allSatisfy { $0.selfUpdate == nil })
        #expect(h.model.selfUpdate == .available(Self.offer, Self.systemOwned))
        #expect(h.told == [FakeNotifier.Post(
            id: BackgroundUpdater.selfUpdateID, title: "BrewxPort 0.9.0 is ready",
            body: "Updating it needs your administrator password and restarts BrewxPort.", target: .updates)])
        h.catalog.script(.outdated, .homebrew, packages: [])
        B.succeed(h.executor, run: 0)
        await settle()
        #expect(h.executor.runs.count == 1)
        #expect(h.selfUpdateRuns.isEmpty)
        // A standard account's Update everything is the password-free mode: the same.
        let standard = await harness(mode: .everything, location: Self.systemOwned, isAdministrator: false)
        await standard.background.checkNow()
        await settle()
        #expect(standard.executor.runs.isEmpty)
        #expect(standard.told.count == 1)
    }

    // MARK: Copies that never update

    @Test func cantUpdateNeverStarts() async throws {
        for mode in [AutoUpdateMode.passwordFree, .everything] {
            let h = await harness(mode: mode, location: Self.stuck)
            await h.background.checkNow()
            await settle()
            #expect(h.executor.runs.isEmpty)
            #expect(h.model.selfUpdate == .available(Self.offer, Self.stuck))
            // Told with its reason, and counted in the badge: moving the app is up to the person.
            #expect(h.told.map(\.body) == [
                "Move BrewxPort to your Applications folder, then open it from there to update it."])
            #expect(h.model.badgeCount == 1)
            #expect(!h.model.updateBrewxPort())
            await settle()
            #expect(h.executor.runs.isEmpty)
        }
    }

    @Test func updateAllLeavesBrewxPortOut() async throws {
        let h = await harness([wget, curl])
        await h.background.checkNow()
        #expect(h.model.selfUpdate == .available(Self.offer, Self.userOwned))
        #expect(Set(h.model.updates.updateAllRequests().map(\.package.id)) == [wget.id, curl.id])
        #expect(h.model.updates.updateAllRequests().count == 2)
        // The badge counts it, the Updates rows don't.
        #expect(h.model.updates.badgeCount == 2)
        #expect(h.model.badgeCount == 3)
        h.model.updateAll()
        try #require(await waitUntil { h.executor.runs.count == 1 })
        #expect(h.selfUpdateRuns.isEmpty)
        h.executor.finish([.done])
        #expect(await waitUntil { !h.model.run.isRunning && !h.model.updates.list.loading && h.model.canMenuUpdate })
        h.model.menuUpdate(engine: nil)
        try #require(await waitUntil { h.executor.runs.count == 2 })
        #expect(h.selfUpdateRuns.isEmpty)
        // BrewxPort alone: the badge shows it, Update all has nothing to do.
        let alone = await harness()
        await alone.background.checkNow()
        #expect(alone.model.badgeCount == 1)
        #expect(!alone.model.canUpdateAll)
    }

    @Test func neverInDemoOrUnsigned() async throws {
        for isDemo in [false, true] {
            let h = await harness([wget], mode: .everything, canSelfUpdate: false, isDemo: isDemo)
            await h.background.checkNow()
            #expect(h.checker.asked.isEmpty)
            #expect(h.model.selfUpdate == nil)
            #expect(h.model.badgeCount == 1)
            #expect(h.told.isEmpty)
            #expect(await h.model.checkForBrewxPortUpdates() == .unavailable(SelfUpdateCopy.cantUpdateItself))
            #expect(h.checker.asked.isEmpty)
            #expect(!h.model.updateBrewxPort())
            await settle()
            #expect(h.selfUpdateRuns.isEmpty)
        }
        // The demo's own services have no checker and never update.
        let demo = try DemoServices.make(DemoTests.options(), delay: .zero)
        #expect(demo.selfUpdates == nil)
        #expect(!demo.canSelfUpdate)
    }

    /// Ruling R12: only a build whose own signature meets the Developer ID requirement for its team updates itself.
    @Test func selfUpdateNeedsTheTeamsDeveloperIDSignature() throws {
        let team = "AB12CD34EF"
        let requirement = try #require(CodeIdentity.requirement(identifier: CodeIdentity.appIdentifier, team: team))
        #expect(requirement.contains(CodeIdentity.developerIDClause))
        var asked: [String] = []
        let allowed = Services.selfUpdateAllowed(isDemo: false, developmentMac: false, team: team) {
            asked.append($0)
            return true
        }
        #expect(allowed)
        #expect(asked == [requirement])
        // An Apple Development build, say: its signature doesn't meet the requirement.
        #expect(!Services.selfUpdateAllowed(isDemo: false, developmentMac: false, team: team) { _ in false })
        // Nor without a team, with a team that isn't one, in the demo or on a development Mac, whatever it's signed
        // with.
        for (demo, developmentMac, team) in [(false, false, nil), (false, false, "not a team"), (true, false, team),
                                             (false, true, team)] as [(Bool, Bool, String?)] {
            #expect(!Services.selfUpdateAllowed(isDemo: demo, developmentMac: developmentMac, team: team) { _ in true })
        }
        // The live check fails closed whatever the test runner is signed with: it's never BrewxPort's release, and a
        // requirement nothing meets or that doesn't compile is a no. (A release build passing it is a VM round.)
        #expect(!CodeIdentity.selfSatisfies("never"))
        #expect(!CodeIdentity.selfSatisfies(requirement))
        #expect(!CodeIdentity.selfSatisfies("not a requirement"))
    }

    // MARK: Checks

    @Test func manualCheckWorksWithChecksOff() async throws {
        let h = await harness(mode: .everything)
        h.background.settings.interval = .never
        h.background.scheduleFromSettings()
        #expect(await h.model.checkForBrewxPortUpdates() == .available(Self.offer, Self.userOwned))
        #expect(h.checker.asked == ["0.8.3"])
        #expect(h.model.selfUpdate == .available(Self.offer, Self.userOwned))
        // The person saw the answer: nothing is posted, and a later check doesn't tell this version again.
        #expect(h.notifier.posts.isEmpty)
        #expect(h.store.data(forKey: BackgroundUpdater.notifiedSelfUpdateKey) == Data("0.9.0".utf8))
        // With checks off nothing runs by itself, Update everything or not.
        await settle()
        #expect(h.executor.runs.isEmpty)
        // Up to date.
        h.checker.offer = nil
        #expect(await h.model.checkForBrewxPortUpdates() == .upToDate)
        #expect(h.model.selfUpdate == nil)
        // GitHub couldn't be asked: the person is told.
        h.checker.error = URLError(.notConnectedToInternet)
        #expect(await h.model.checkForBrewxPortUpdates() == .failed(SelfUpdateCopy.checkFailed))
        #expect(h.notifier.posts.isEmpty)
    }

    @Test func checkFailureIsSilent() async throws {
        let h = await harness([wget])
        h.checker.error = URLError(.notConnectedToInternet)
        await h.background.checkNow()
        #expect(h.checker.asked == ["0.8.3"])
        #expect(h.model.selfUpdate == nil)
        // The packages' check went on as usual, and nothing was said about BrewxPort.
        #expect(h.background.lastChecked == B.start)
        #expect(h.notifier.posts.map(\.id) == [BackgroundUpdater.availableID])
        // Found once, then a check that fails: what was found stays, and nothing more is said.
        h.checker.error = nil
        await h.background.checkNow()
        #expect(h.model.selfUpdate == .available(Self.offer, Self.userOwned))
        #expect(h.told.count == 1)
        h.checker.error = URLError(.timedOut)
        await h.background.checkNow()
        #expect(h.model.selfUpdate == .available(Self.offer, Self.userOwned))
        #expect(h.told.count == 1)
        #expect(h.notifier.posts.count == 2)
    }

    // MARK: The person's Update

    @Test func personsUpdateStartsAtOnceUnlessSomethingIsGoing() async throws {
        let h = await harness([wget], location: Self.systemOwned)
        await h.background.checkNow()
        // The window being open doesn't hold the person's own click back; a sheet or a run does.
        h.model.mainWindowShowing = true
        h.model.showingOpenPanel = true
        #expect(!h.model.updateBrewxPort())
        h.model.showingOpenPanel = false
        h.model.updateAll()
        try #require(await waitUntil { h.executor.runs.count == 1 })
        #expect(!h.model.updateBrewxPort())
        h.executor.finish([.done])
        #expect(await waitUntil { !h.model.run.isRunning })
        // Root-owned: the window comes forward for the password sheet, which says BrewxPort restarts.
        #expect(h.model.updateBrewxPort())
        #expect(h.windowOpens.count == 1)
        try #require(await waitUntil { h.executor.runs.count == 2 })
        #expect(h.executor.runs[1].steps == [Self.step(systemOwned: true)])
        #expect(h.executor.runs[1].reason == SelfUpdateCopy.passwordReason + Self.restartNote)
        #expect(h.model.lastRunOrigin == .user)
        // Nothing found: nothing to do.
        let none = await harness(offer: nil)
        await none.background.checkNow()
        #expect(none.model.selfUpdate == nil)
        #expect(!none.model.updateBrewxPort())
    }

    // MARK: Restarting after the run

    /// Ruling R14: the password run's summary goes out before BrewxPort quits for the new copy, from the run's own
    /// results (the lists aren't loaded again), and nothing new starts meanwhile.
    @Test func packageSummaryGoesOutBeforeTheRestart() async throws {
        let relauncher = FakeRelauncher()
        let h = await harness([curl], mode: .everything, location: Self.systemOwned, relauncher: relauncher)
        var postsAtQuit: [Int] = []
        h.model.terminate = { _ in postsAtQuit.append(h.notifier.posts.count) }
        var observed = 0
        h.model.addRunEndedObserver { observed += 1 }
        await h.background.checkNow()
        try #require(await waitUntil { h.executor.runs.count == 1 })
        #expect(h.executor.runs[0].steps.last == Self.step(systemOwned: true))
        let reloads = h.model.listReloadCount
        B.succeed(h.executor, run: 0)
        #expect(await waitUntil { !postsAtQuit.isEmpty })
        #expect(h.summaries.map(\.title) == ["Updated 1"])
        #expect(h.summaries.first?.body == "curl")
        #expect(postsAtQuit == [h.notifier.posts.count])
        // Back with the window (the person answered the password); nothing else of the run's end happened.
        #expect(relauncher.calls.map(\.openWindow) == [true])
        #expect(observed == 0)
        #expect(h.model.listReloadCount == reloads)
        #expect(!h.model.start(ActionPlan(steps: [PlanFixtures.formula()], problems: [], notes: [], reason: "x")))
        #expect(h.executor.runs.count == 1)
    }

    /// Ruling R15: the helper swapped the app, but its reply was lost, so the step failed. The installed copy is the
    /// offered version, so BrewxPort restarts rather than run on over the new bundle.
    @Test func lostHelperReplyAfterTheSwapStillRestarts() async throws {
        let failed: [RunEvent] = [.started(0), .finished(0, 1), .done]
        func restarts(installed: String?, systemOwned: Bool = true, events: [RunEvent] = failed) async -> [Bool] {
            let relauncher = FakeRelauncher()
            let model = BrewxPortAppModel(services: F.services(executor: FakeRunExecutor(events: events),
                                                               helper: FakeHelperManager(), relauncher: relauncher))
            model.appBundle = Self.app
            let app = Self.app
            model.installedAppVersion = { $0 == app ? installed : nil }
            model.terminate = { _ in }
            model.quitNoticePause = { _ in }
            let plan = ActionPlan(steps: [Self.step(systemOwned: systemOwned)], problems: [], notes: [], reason: "x")
            #expect(model.start(plan))
            #expect(await waitUntil { !model.run.isRunning })
            return relauncher.calls.map(\.openWindow)
        }
        // Ruling R23: the same for the person's own copy, swapped in this process: `replaceItemAt` can throw after
        // the exchange, so a failed step doesn't prove the old app is still there.
        for systemOwned in [true, false] {
            #expect(await restarts(installed: "0.9.0", systemOwned: systemOwned) == [true])
            // It really failed: the old version is still in place, or it can't be read.
            #expect(await restarts(installed: "0.8.3", systemOwned: systemOwned).isEmpty)
            #expect(await restarts(installed: nil, systemOwned: systemOwned).isEmpty)
        }
        // A step that never ran (the password was refused) isn't taken for a swap.
        #expect(await restarts(installed: "0.9.0", events: [.passwordRejected, .done]).isEmpty)
    }

    /// Ruling R23: `replaceItemAt` can throw after it has exchanged the two apps. The person's own copy is then the
    /// new version although its step failed, so BrewxPort restarts rather than run on over the new bundle. A real
    /// `RunSession` runs the real installer on a temporary copy; only the swap is made to throw after the exchange.
    /// Both ways in: the person's Update (download and swap in one go) and an automatic update prepared ahead.
    @Test func ownSwapThatThrowsAfterTheExchangeStillRestarts() async throws {
        struct AfterTheExchange: Error {}
        for preparedAhead in [false, true] {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("r23-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            let bundle = folder.appendingPathComponent("Applications/BrewxPort.app")
            try Self.makeApp(at: bundle, version: "0.8.3")
            let staging = folder.appendingPathComponent("staging")
            let installer = SelfUpdateInstaller(
                bundle: bundle, running: "0.8.3",
                prepare: { offer, _, _ throws(SelfUpdateError) -> URL in
                    let app = staging.appendingPathComponent("\(UUID().uuidString)/unpacked/BrewxPort.app")
                    do { try Self.makeApp(at: app, version: offer.version) } catch { throw .cantUpdate("no staging") }
                    return app
                },
                recheck: { _, _ throws(SelfUpdateError) in },
                swap: { destination, staged in
                    try SelfUpdateInstaller.swapAsUser(destination, staged)
                    throw AfterTheExchange()
                })
            let staged = preparedAhead ? try await installer.prepare(Self.offer, log: { _ in }) : nil
            let session = RunSession(runner: UIFakeRunner(), helper: NoHelper(), passwords: NoPasswords(),
                                     askpassPath: "/nonexistent/brewxport-askpass", askpassRequirement: nil,
                                     selfUpdater: installer)
            let relauncher = FakeRelauncher()
            let model = BrewxPortAppModel(services: F.services(executor: session, helper: FakeHelperManager(),
                                                               relauncher: relauncher))
            model.appBundle = bundle
            model.terminate = { _ in }
            model.quitNoticePause = { _ in }
            let step = RunStep.selfUpdate(Self.offer, systemOwned: false, staged: staged)
            #expect(model.start(ActionPlan(steps: [step], problems: [], notes: [], reason: "x")))
            #expect(await waitUntil { !model.run.isRunning })
            // The step failed, but the copy in place is the new version (read from its Info.plist): BrewxPort
            // restarts onto it.
            #expect(model.run.steps.map(\.state) == [.failed(-1)])
            #expect(model.installedAppVersion(bundle) == Self.offer.version)
            #expect(relauncher.calls.map(\.openWindow) == [true], "prepared ahead: \(preparedAhead)")
        }
    }

    /// A bundle with only an Info.plist giving `version`.
    nonisolated static func makeApp(at app: URL, version: String) throws {
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": version],
                                                       format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
    }

    /// A helper that's never reached: the person's own copy updates without it.
    struct NoHelper: HelperConnecting {
        struct Unreachable: Error {}
        func authorize(_ secret: SecretBuffer) async throws -> Data { throw Unreachable() }
        func runPort(authorization: Data, arguments: [String],
                     onOutput: @escaping @Sendable (OutputEvent) -> Void) async throws -> Int32 { throw Unreachable() }
        func setUpEngine(authorization: Data, target: SetupTarget,
                         onOutput: @escaping @Sendable (OutputEvent) -> Void) async throws -> Int32 {
            throw Unreachable()
        }
        func replaceApp(version: String, authorization: Data,
                        onOutput: @escaping @Sendable (OutputEvent) -> Void) async throws -> (Int32, String?) {
            throw Unreachable()
        }
        func restartHelper() async -> Bool { false }
        func endAuthorization() async {}
    }

    /// No password is ever asked for.
    struct NoPasswords: PasswordProviding {
        func password(reason: String, previousAttemptFailed: Bool) async -> SecretBuffer? { nil }
    }

    /// The live reader reads the Info.plist file, not the running copy's cached one.
    @Test func installedVersionIsReadFromTheBundlesInfoPlist() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bundle = folder.appendingPathComponent("BrewxPort.app")
        let contents = bundle.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "1.2.3"],
                                                       format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        let model = BrewxPortAppModel(services: F.services())
        #expect(model.installedAppVersion(bundle) == "1.2.3")
        #expect(model.installedAppVersion(folder) == nil)
    }
}
