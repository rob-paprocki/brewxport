import Testing
@testable import BrewxPortRun

struct HelperStateDisplayTests {
    @Test func sidebarSubtitleForEachState() {
        #expect(HelperStateDisplay.shortText(for: nil) == "Checking…")
        #expect(HelperStateDisplay.shortText(for: .notRegistered) == "Not set up")
        #expect(HelperStateDisplay.shortText(for: .requiresApproval) == "Needs approval")
        #expect(HelperStateDisplay.shortText(for: .enabled) == "Ready")
        #expect(HelperStateDisplay.shortText(for: .outdated) == "Out of date")
        #expect(HelperStateDisplay.shortText(for: .failed("x")) == "Not working")
    }

    @Test func warningOnlyWhenTheHelperNeedsTheUser() {
        #expect(HelperStateDisplay.symbol(for: .enabled) == "checkmark.circle.fill")
        #expect(HelperStateDisplay.symbol(for: .requiresApproval) == "exclamationmark.triangle.fill")
        #expect(HelperStateDisplay.symbol(for: .failed("x")) == "exclamationmark.triangle.fill")
        for state: HelperState? in [nil, .notRegistered, .outdated] {
            #expect(HelperStateDisplay.symbol(for: state) == "minus.circle")
        }
    }

    /// An older helper still running: say so, say what clears it (a switch in Login Items, or a restart), and offer
    /// Open Login Items and Check again, never Reinstall helper (ruling R19).
    @Test func oldHelperRunningSaysWhatToDo() {
        let text = HelperStateDisplay.text(for: .oldHelperRunning)
        #expect(text.contains("older copy of BrewxPort's helper"))
        #expect(text.contains("System Settings > General > Login Items & Extensions"))
        #expect(text.contains("restart your Mac"))
        #expect(text.contains("Check again"))
        #expect(!text.contains("—"))
        #expect(!HelperStateDisplay.shortText(for: .oldHelperRunning).isEmpty)
        #expect(HelperStateDisplay.shortText(for: .oldHelperRunning) != HelperStateDisplay.shortText(for: .failed("x")))
        #expect(HelperStateDisplay.symbol(for: .oldHelperRunning) == "exclamationmark.triangle.fill")
        #expect(HelperStateDisplay.offersLoginItems(.oldHelperRunning))
        #expect(!HelperStateDisplay.offersReinstall(.oldHelperRunning))
    }

    /// The run panel has no Check again, only Open Login Items under its note, so its wording for an older helper
    /// points there instead. Every other state reads the same in both places.
    @Test func runPanelWordingPointsAtWhatItHas() {
        let run = HelperStateDisplay.runText(for: .oldHelperRunning)
        #expect(run.contains("older copy of BrewxPort's helper"))
        #expect(run.contains("Open Login Items"))
        #expect(run.contains("restart your Mac"))
        #expect(!run.contains("Check again"))
        #expect(!run.contains("—"))
        for state: HelperState? in [nil, .notRegistered, .requiresApproval, .enabled, .outdated, .failed("x")] {
            let name = String(describing: state)
            #expect(HelperStateDisplay.runText(for: state) == HelperStateDisplay.text(for: state), "\(name)")
        }
    }

    @Test func aboutTextNamesWhereMacOSListsIt() {
        #expect(HelperStateDisplay.about.contains("Login Items & Extensions"))
        #expect(!HelperStateDisplay.about.contains("\n"))
    }
}
