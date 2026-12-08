// BrewxPortHelper: the root LaunchDaemon (SMAppService, bundled by Task 11). It runs only allow-listed MacPorts
// `port` commands, sets up the allow-listed package managers (`setUpEngine`) and replaces a root-owned
// /Applications/BrewxPort.app with a verified release (`replaceApp`), for a client that matches
// BrewxPortClientRequirement and holds the com.brewxport.run right. `restart` ends it so launchd runs a newer binary,
// and so does finding its own program file replaced (`HelperLifecycle`).
import Foundation
import BrewxPortRun

guard getuid() == 0 else {
    // Outside launchd as root, setting the right could put up a dialog; never try.
    FileHandle.standardError.write(Data("BrewxPortHelper runs only as a root LaunchDaemon.\n".utf8))
    exit(EXIT_FAILURE)
}
helperLog.notice("starting, version \(brewxPortHelperVersion)")

let requirement = HelperClientRequirement.read(from: Bundle.main.infoDictionary)
if requirement == nil {
    helperLog.fault("no usable \(brewxPortClientRequirementKey, privacy: .public) in Info.plist; refusing every connection")
}

// R8: overwrite whatever com.brewxport.run says now, so a weaker definition planted earlier can't stand.
let rightInstall = HelperAuthorization.installRight()
let rightReady = rightInstall == .installed
if !rightReady {
    helperLog.fault("couldn't install \(brewxPortRunRight, privacy: .public) (\(String(describing: rightInstall), privacy: .public)); refusing every run")
}

/// Runs `work` on the main queue once `delay` has passed.
let runAfter: HelperLifecycle.Schedule = { delay, work in
    let (seconds, attoseconds) = delay.components
    let interval = Double(seconds) + Double(attoseconds) / 1e18
    DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: work)
}

// R19: the helper never exits on its own otherwise, so it would outlive a BrewxPort replaced under it, and the app
// can't validate a helper whose program file is gone. Its full path comes from the kernel: launchd's argv[0] is
// relative to the bundle.
let lifecycle = HelperLifecycle(executable: HelperLifecycle.ownExecutablePath(), schedule: runAfter) {
    helperLog.notice("exiting: its program file changed, so launchd starts the new one on the next request")
    exit(EXIT_SUCCESS)
}
if !lifecycle.watchesProgramFile {
    helperLog.error("couldn't read its own program file; it won't notice BrewxPort being replaced")
}

let listener = NSXPCListener(machServiceName: brewxPortHelperMachService)
if let requirement { listener.setConnectionCodeSigningRequirement(requirement) }
// `restart`: the reply goes out first; a moment later the helper exits, and launchd starts the binary that's in the
// app bundle now on the next request, under the same registration.
let delegate = ListenerDelegate(requirement: requirement, rightReady: rightReady, lifecycle: lifecycle) {
    runAfter(HelperLifecycle.exitDelay) {
        helperLog.notice("exiting for a restart")
        exit(EXIT_SUCCESS)
    }
}
listener.delegate = delegate
listener.resume()
dispatchMain()
