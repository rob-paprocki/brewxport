import Foundation
import BrewxPortRun

/// Every word the person reads about BrewxPort's own update, in one place so the copy can be read and edited as a
/// whole: the Updates banner, the menu bar line, Check for BrewxPort Updates…, the notification, the password sheet,
/// the quit alert and the one-time "updated" note.
///
/// Five strings live in `BrewxPortRun`, which can't import this module, so they are written there and kept in step
/// by hand: the run step's title ("Update BrewxPort to <version>", `RunRouting.selfUpdate`), the advice for a copy
/// that can't update in place (`SelfUpdateLocation.moveToApplications`) and for one already in Applications that
/// this account can't replace (`SelfUpdateLocation.notThisAccounts`), the refusal when a copy never updates itself
/// (`RunSession.cantSelfUpdate`, the same words as `cantUpdateItself`), and the start of a failed swap's words
/// (`SelfUpdateError.swapFailedText`, shared by this process's installer and the helper).
public enum SelfUpdateCopy {
    // MARK: Updates page

    /// What the Updates page shows above the list: a headline, an optional second line, and whether Update is there.
    public struct Banner: Equatable, Sendable {
        public var title: String
        public var note: String?
        /// False for a copy that can't update in place: the note says why, and there is no Update button.
        public var canUpdate: Bool
    }

    public static let whatsNew = "What's new"
    public static let update = "Update"
    public static let dismiss = "Dismiss"
    public static func updateHelp(_ version: String) -> String { "Update BrewxPort to \(version)" }
    public static let notNow = "Not now"
    public static let ok = "OK"
    public static let passwordNote = "Needs your administrator password."

    public static func banner(_ offer: SelfUpdateOffer, _ location: SelfUpdateLocation) -> Banner {
        let title = "BrewxPort \(offer.version) is ready."
        switch location {
        case .userOwned: return Banner(title: title, note: nil, canUpdate: true)
        case .systemOwned: return Banner(title: title, note: passwordNote, canUpdate: true)
        case .cantUpdate(let reason): return Banner(title: title, note: reason, canUpdate: false)
        }
    }

    /// The one-time note after a restart for an update: "BrewxPort was updated to 0.9.0."
    public static func updatedNote(_ version: String) -> String { "BrewxPort was updated to \(version)." }

    // MARK: Menu bar, notification

    /// The menu bar line.
    public static func menuLine(_ version: String) -> String { "BrewxPort \(version) is ready" }

    /// The menu bar while the update runs, in place of a step title after a verb.
    public static let updating = "Updating BrewxPort…"

    /// The notification's title; its body says what Update will do (`readyBody`).
    public static func readyTitle(_ version: String) -> String { "BrewxPort \(version) is ready" }

    public static func readyBody(_ location: SelfUpdateLocation) -> String {
        switch location {
        case .userOwned: "Updating it restarts BrewxPort."
        case .systemOwned: "Updating it needs your administrator password and restarts BrewxPort."
        case .cantUpdate(let reason): reason
        }
    }

    /// The notice when BrewxPort was updated but neither way of opening the new copy worked.
    public static let updatedTitle = "BrewxPort was updated"
    public static let openAgain = "Open it again to finish."

    // MARK: Check for BrewxPort Updates…

    public static let checkCommand = "Check for BrewxPort Updates…"

    /// The answer to the command: a title, a message, and the offer when there is an Update button.
    public struct CheckAlert: Equatable, Sendable {
        public var title: String
        public var message: String
        /// Non-nil only when the person can update from here.
        public var offer: SelfUpdateOffer?
    }

    public static func checkAlert(_ result: SelfUpdateCheckResult, running: String) -> CheckAlert {
        switch result {
        case .upToDate:
            return CheckAlert(title: "BrewxPort is up to date", message: "You have the latest version, \(running).",
                              offer: nil)
        case .available(let offer, let location):
            let title = readyTitle(offer.version)
            switch location {
            case .userOwned:
                return CheckAlert(title: title, message: "You have \(running). Updating restarts BrewxPort.",
                                  offer: offer)
            case .systemOwned:
                return CheckAlert(
                    title: title,
                    message: "You have \(running). Updating needs your administrator password and restarts BrewxPort.",
                    offer: offer)
            case .cantUpdate(let reason):
                return CheckAlert(title: title, message: reason, offer: nil)
            }
        case .failed(let text):
            return CheckAlert(title: "BrewxPort couldn't check for updates", message: text, offer: nil)
        case .unavailable(let text):
            return CheckAlert(title: "BrewxPort can't update itself", message: text, offer: nil)
        }
    }

    /// When GitHub couldn't be asked, or its answer couldn't be read.
    public static let checkFailed = "BrewxPort couldn't check for a newer version. Try again in a moment."
    /// A copy that never updates itself (the demo, or a build that isn't BrewxPort's signed release).
    public static let cantUpdateItself = "This copy of BrewxPort can't update itself."

    // MARK: Runs

    /// What the password prompt says for a run that only updates BrewxPort, and what it adds when the update is among
    /// other steps (`ActionPlan` adds it once).
    public static let passwordReason = "BrewxPort needs an administrator password to update itself."
    public static let restartNote = " BrewxPort restarts when it's done."

    /// In the notes that say what was left out: "…and the BrewxPort update need BrewxPort's helper".
    static let updateInList = "the BrewxPort update"
    static let updateAlone = "The BrewxPort update needs"

    // MARK: Quit

    /// The alert when the person quits during a run. A BrewxPort update can't be stopped once it has started, so while
    /// it runs the alert says that. Quitting still goes through `cancelForQuit`, which gives up after
    /// `BrewxPortTimeouts.quitCancel`, so the alert promises no wait.
    public struct QuitAlert: Equatable, Sendable {
        public var message: String
        public var detail: String
        public var quit: String
        public var keep: String
    }

    public static func quitAlert(selfUpdateRunning: Bool) -> QuitAlert {
        if selfUpdateRunning {
            return QuitAlert(message: "BrewxPort is updating",
                             detail: "An update can't be stopped once it starts. Quitting now may leave it unfinished. "
                                 + "BrewxPort will offer the update again the next time it opens.",
                             quit: "Quit anyway", keep: "Keep running")
        }
        return QuitAlert(message: "A run is in progress",
                         detail: "Quitting now stops the step that's running and skips the rest.",
                         quit: "Cancel the run and quit", keep: "Keep running")
    }
}
