import Foundation
import BrewxPortCore
import BrewxPortRun

/// The steps that can actually run, decided just before a run starts.
public enum RunPreflight {
    /// A standard account (`isAdministrator == false`) keeps only the steps that need no password (the user's own
    /// commands, and the update of a BrewxPort the person owns): `RunSession` refuses a whole run that has any root
    /// route, so filtering here is what lets the user's own steps run.
    /// Otherwise, while the helper isn't `.enabled`, the steps for the helper are left out. A nil
    /// `isAdministrator` keeps everything, and `RunSession` decides. Each note names the steps it left out.
    ///
    /// `helperUnavailableReason` replaces the helper-state text in the note (Task 6 passes `services.setupProblem`
    /// when there's no helper outside demo mode).
    public static func filter(_ steps: [RunStep], helperState: HelperState?, isAdministrator: Bool?,
                              helperUnavailableReason: String? = nil) -> (steps: [RunStep], notes: [String]) {
        if isAdministrator == false {
            let (kept, droppedSteps) = split(steps, dropping: { RunRouting.route(for: $0).needsPassword })
            let dropped = droppedSteps.map(\.title)
            guard !dropped.isEmpty else { return (steps, []) }
            return (withoutLoneHomebrewRefresh(kept),
                    ["Skipped \(dropped.joined(separator: "; ")): \(dropped.count == 1 ? "it needs" : "they need") "
                     + "an administrator account, and this one isn't."])
        }
        guard helperState != .enabled else { return (steps, []) }
        let (kept, droppedSteps) = split(steps, dropping: usesHelper)
        guard !droppedSteps.isEmpty else { return (steps, []) }
        let dropped = droppedSteps.map(\.title)
        let why = helperUnavailableReason ?? HelperStateDisplay.runText(for: helperState)
        return (kept, ["Skipped \(dropped.joined(separator: "; ")). \(helperWork(droppedSteps)) BrewxPort's helper, "
                       + "and it isn't ready: \(why)"])
    }

    /// Splits `steps` into kept and dropped, in order. A step is dropped when `drop` says so, when it
    /// `dependsOnPrevious` and the step before it (in the original order) was dropped, or when it
    /// `requiresAllEarlier` and any earlier step was dropped (any earlier step of its `gateGroup`, when it has one),
    /// or when it `requiresPassedCheck` and an earlier check step was dropped.
    static func split(_ steps: [RunStep], dropping drop: (RunStep) -> Bool) -> (kept: [RunStep], dropped: [RunStep]) {
        var kept: [RunStep] = [], dropped: [RunStep] = []
        var previousDropped = false
        for step in steps {
            previousDropped = drop(step) || (step.dependsOnPrevious && previousDropped)
                || (step.requiresAllEarlier
                    && dropped.contains { step.gateGroup == nil || $0.gateGroup == step.gateGroup })
                || (step.requiresPassedCheck && dropped.contains { $0.verifyInstalled != nil })
            if previousDropped { dropped.append(step) } else { kept.append(step) }
        }
        return (kept, dropped)
    }

    /// `steps` without a Homebrew refresh that has no Homebrew step left after it (a standard account's run whose
    /// Homebrew updates were all casks): it was there only for those updates, so it goes too, unnamed in the note.
    /// BrewxPort's own update isn't a Homebrew step, whatever its placeholder engine says.
    static func withoutLoneHomebrewRefresh(_ steps: [RunStep]) -> [RunStep] {
        steps.indices.compactMap { index in
            let step = steps[index]
            guard step.isHomebrewRefresh else { return step }
            return steps[(index + 1)...].contains {
                $0.selfUpdate == nil && $0.engine == .homebrew && !$0.isHomebrewRefresh
            } ? step : nil
        }
    }

    /// True for the MacPorts steps, the setup steps and a root-owned BrewxPort's update, which all go through the
    /// helper.
    public static func usesHelper(_ step: RunStep) -> Bool {
        let route = RunRouting.route(for: step)
        return route == .helper || route == .helperSetup || route == .helperSelfUpdate
    }

    /// What the helper steps do, with the verb, for the note: "MacPorts updates need", "The BrewxPort update needs",
    /// "MacPorts updates and the BrewxPort update need", "MacPorts changes, engine setup steps and the BrewxPort
    /// update need" (`packageWork` words the rest).
    static func helperWork(_ steps: [RunStep]) -> String {
        let others = steps.filter { $0.selfUpdate == nil }
        guard others.count < steps.count else { return packageWork(others) + " need" }
        guard !others.isEmpty else { return SelfUpdateCopy.updateAlone }
        return RuntimeHolds.list(packageWorkItems(others) + [SelfUpdateCopy.updateInList]) + " need"
    }

    /// What the helper steps other than BrewxPort's update do: "MacPorts installs", "MacPorts updates" or "MacPorts
    /// removals" when they all do one thing, "MacPorts changes" for a mix, "Engine setup steps" when all are setup.
    static func packageWork(_ steps: [RunStep]) -> String {
        packageWorkItems(steps).joined(separator: " and ")
    }

    /// `packageWork` as the things it lists, so a longer list can join them with commas.
    static func packageWorkItems(_ steps: [RunStep]) -> [String] {
        if steps.allSatisfy({ $0.setupTarget != nil || $0.dependsOnPrevious }) { return ["Engine setup steps"] }
        if steps.contains(where: { $0.setupTarget != nil }) { return ["MacPorts changes", "engine setup steps"] }
        let operations = Set(steps.map(\.operation))
        guard operations.count == 1, let operation = operations.first else { return ["MacPorts changes"] }
        switch operation {
        case .install: return ["MacPorts installs"]
        case .upgrade: return ["MacPorts updates"]
        case .remove: return ["MacPorts removals"]
        case .markRequested, .markDependency, .repair: return ["MacPorts changes"]
        }
    }
}
