import Foundation

/// What the helper row says, and whether it offers "Open Login Items".
public enum HelperStateDisplay {
    public static func text(for state: HelperState?) -> String {
        switch state {
        case nil: "Checking BrewxPort's helper…"
        case .notRegistered?: "BrewxPort's helper isn't set up yet."
        case .requiresApproval?:
            "BrewxPort's helper needs your approval. Turn on BrewxPort in System Settings > General > Login Items & "
                + "Extensions. If it's already on, turn it off and on again."
        case .enabled?: "BrewxPort's helper is ready."
        case .outdated?: "BrewxPort's helper is out of date. BrewxPort will replace it."
        case .failed(let reason)?: "BrewxPort's helper isn't working: \(reason)"
        case .oldHelperRunning?:
            "An older copy of BrewxPort's helper is still running, and BrewxPort can't use it. Turn BrewxPort off "
                + "and on again in System Settings > General > Login Items & Extensions, or restart your Mac. Then "
                + "click Check again."
        }
    }

    /// The run panel's wording, in the note that says why steps were skipped. The panel has no Check again, only Open
    /// Login Items under that note, so an older helper's wording points there. Every other state reads as `text`.
    public static func runText(for state: HelperState?) -> String {
        guard state == .oldHelperRunning else { return text(for: state) }
        return "An older copy of BrewxPort's helper is still running, and BrewxPort can't use it. Click Open Login "
            + "Items below and turn BrewxPort off and on again, or restart your Mac. Then try again."
    }

    /// The sidebar row's subtitle.
    public static func shortText(for state: HelperState?) -> String {
        switch state {
        case nil: "Checking…"
        case .notRegistered?: "Not set up"
        case .requiresApproval?: "Needs approval"
        case .enabled?: "Ready"
        case .outdated?: "Out of date"
        case .failed?: "Not working"
        case .oldHelperRunning?: "Old copy running"
        }
    }

    /// The sidebar row's status symbol: a tick when ready, a warning when it needs you.
    public static func symbol(for state: HelperState?) -> String {
        switch state {
        case .enabled?: "checkmark.circle.fill"
        case .requiresApproval?, .failed?, .oldHelperRunning?: "exclamationmark.triangle.fill"
        case nil, .notRegistered?, .outdated?: "minus.circle"
        }
    }

    /// The helper page's explanation.
    public static let about = """
        The helper does the work that needs your administrator password: MacPorts installs and updates, and \
        setting up a package manager. Homebrew and nanobrew packages never use it. It asks for your password \
        each time and does nothing in between. macOS lists it in System Settings under General > Login Items \
        & Extensions, where you can turn it off.
        """

    /// Login Items is where the person approves the helper, and where switching BrewxPort off and on ends an older
    /// helper that's still running.
    public static func offersLoginItems(_ state: HelperState?) -> Bool {
        state == .requiresApproval || state == .oldHelperRunning
    }

    /// "Reinstall helper" is offered only for `.failed`, and only ever runs when the user clicks it. Never for
    /// `.oldHelperRunning`: unregistering doesn't end that process, and registering again then fails.
    public static func offersReinstall(_ state: HelperState?) -> Bool {
        if case .failed? = state { return true }
        return false
    }
}
