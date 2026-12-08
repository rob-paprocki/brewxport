import Testing
import Foundation
import BrewxPortCore
import BrewxPortRun
@testable import BrewxPortUI

/// Every word the person reads about BrewxPort's own update comes from `SelfUpdateCopy`.
@MainActor @Suite struct SelfUpdateCopyTests {
    typealias F = AppFixtures

    static let offer = PlanFixtures.offer
    static let user = SelfUpdateLocation.userOwned(F.selfUpdateApp)
    static let system = SelfUpdateLocation.systemOwned(F.selfUpdateApp)
    static let stuck = SelfUpdateLocation.cantUpdate(reason: "Move it.")

    @Test func bannerTextPerLocation() {
        #expect(SelfUpdateCopy.banner(Self.offer, Self.user)
                == SelfUpdateCopy.Banner(title: "BrewxPort 0.9.0 is ready.", note: nil, canUpdate: true))
        // A root-owned copy says why the password sheet comes.
        #expect(SelfUpdateCopy.banner(Self.offer, Self.system)
                == SelfUpdateCopy.Banner(title: "BrewxPort 0.9.0 is ready.",
                                         note: "Needs your administrator password.", canUpdate: true))
        // One that can't update shows the reason instead of Update.
        #expect(SelfUpdateCopy.banner(Self.offer, Self.stuck)
                == SelfUpdateCopy.Banner(title: "BrewxPort 0.9.0 is ready.", note: "Move it.", canUpdate: false))
    }

    @Test func checkAnswersPerResult() {
        #expect(SelfUpdateCopy.checkAlert(.upToDate, running: "0.8.3")
                == SelfUpdateCopy.CheckAlert(title: "BrewxPort is up to date",
                                             message: "You have the latest version, 0.8.3.", offer: nil))
        let user = SelfUpdateCopy.checkAlert(.available(Self.offer, Self.user), running: "0.8.3")
        #expect(user.title == "BrewxPort 0.9.0 is ready")
        #expect(user.message == "You have 0.8.3. Updating restarts BrewxPort.")
        #expect(user.offer == Self.offer)
        let system = SelfUpdateCopy.checkAlert(.available(Self.offer, Self.system), running: "0.8.3")
        #expect(system.message == "You have 0.8.3. Updating needs your administrator password and restarts BrewxPort.")
        #expect(system.offer == Self.offer)
        // A copy that can't update gets the reason and no Update button.
        let stuck = SelfUpdateCopy.checkAlert(.available(Self.offer, Self.stuck), running: "0.8.3")
        #expect(stuck.message == "Move it.")
        #expect(stuck.offer == nil)
        #expect(SelfUpdateCopy.checkAlert(.failed("No luck."), running: "0.8.3")
                == SelfUpdateCopy.CheckAlert(title: "BrewxPort couldn't check for updates", message: "No luck.",
                                             offer: nil))
        #expect(SelfUpdateCopy.checkAlert(.unavailable("Never."), running: "0.8.3").title
                == "BrewxPort can't update itself")
    }

    @Test func notificationAndRunTextsStayPut() {
        #expect(SelfUpdateCopy.readyTitle("0.9.0") == "BrewxPort 0.9.0 is ready")
        #expect(SelfUpdateCopy.readyBody(Self.user) == "Updating it restarts BrewxPort.")
        #expect(SelfUpdateCopy.readyBody(Self.system)
                == "Updating it needs your administrator password and restarts BrewxPort.")
        #expect(SelfUpdateCopy.readyBody(Self.stuck) == "Move it.")
        #expect(SelfUpdateCopy.updating == "Updating BrewxPort…")
        #expect(SelfUpdateCopy.updatedTitle == "BrewxPort was updated")
        #expect(SelfUpdateCopy.openAgain == "Open it again to finish.")
        #expect(SelfUpdateCopy.restartNote == " BrewxPort restarts when it's done.")
    }

    @Test func updatedNoteShowsOnceFromTheStoredVersion() {
        let store = MemoryStore()
        let model = BrewxPortAppModel(services: F.services(store: store))
        #expect(model.updatedNote == nil)
        store.set(Data("0.9.0".utf8), forKey: LaunchMode.updatedToVersionKey)
        model.loadUpdatedNote()
        #expect(model.updatedNote == "BrewxPort was updated to 0.9.0.")
        // Taken from the store, so the next launch doesn't show it again.
        #expect(store.data(forKey: LaunchMode.updatedToVersionKey) == nil)
        model.dismissUpdatedNote()
        #expect(model.updatedNote == nil)
        model.loadUpdatedNote()
        #expect(model.updatedNote == nil)
    }

    @Test func quitAlertSaysAnUpdateCantBeStopped() {
        let normal = SelfUpdateCopy.quitAlert(selfUpdateRunning: false)
        #expect(normal.message == "A run is in progress")
        #expect(normal.detail == "Quitting now stops the step that's running and skips the rest.")
        #expect(normal.quit == "Cancel the run and quit")
        let updating = SelfUpdateCopy.quitAlert(selfUpdateRunning: true)
        #expect(updating.message == "BrewxPort is updating")
        #expect(updating.detail == "An update can't be stopped once it starts. Quitting now may leave it unfinished. "
                + "BrewxPort will offer the update again the next time it opens.")
        #expect(updating.quit == "Quit anyway")
        #expect(updating.keep == "Keep running")
        // Quitting waits only for `BrewxPortTimeouts.quitCancel`, so the alert promises no wait (ruling R17).
        for text in [updating.detail, updating.quit] {
            #expect(!text.contains("when it's done"))
        }
    }

    @Test func runControllerKnowsWhenTheUpdateIsRunning() async {
        let executor = FakeRunExecutor(events: [.started(0)], hang: true)
        let services = F.services(catalog: FakeCatalog(), executor: executor, helper: FakeHelperManager())
        let model = await F.updatesModel([], executor: executor, services: services)
        #expect(!model.run.selfUpdateRunning)
        let plan = ActionPlan(steps: [PlanFixtures.selfUpdate(systemOwned: false)], problems: [], notes: [],
                              reason: "x")
        #expect(model.start(plan))
        #expect(await waitUntil { model.run.selfUpdateRunning })
        executor.finish([.finished(0, -1), .done])
        #expect(await waitUntil { !model.run.isRunning })
        #expect(!model.run.selfUpdateRunning)
    }

    /// The quit during the update goes through the usual `cancelForQuit` with its default bound (the alert's first
    /// button calls exactly this), so the wording, not the flow, is what R17 changed.
    @Test func quitDuringTheUpdateUsesCancelForQuit() async {
        let executor = FakeRunExecutor(events: [.started(0)], hang: true)
        let services = F.services(catalog: FakeCatalog(), executor: executor, helper: FakeHelperManager())
        let model = await F.updatesModel([], executor: executor, services: services)
        let plan = ActionPlan(steps: [PlanFixtures.selfUpdate(systemOwned: false)], problems: [], notes: [],
                              reason: "x")
        #expect(model.start(plan))
        #expect(await waitUntil { model.run.selfUpdateRunning })
        #expect(model.run.quitDecision() == .confirm)
        #expect(await model.run.cancelForQuit())
        #expect(!model.run.isRunning)
    }
}
