import AppKit
import Foundation

extension BrewxPortAppModel {
    /// BrewxPort > Check for BrewxPort Updates…: asks now and answers in an alert. The alert has Update when the
    /// person can update from here, and What's new for the release page. The words are `SelfUpdateCopy.checkAlert`.
    /// While the alert is up it counts as modal (`showingSelfUpdateCheckAlert`, ruling R24); that ends before its
    /// button's action, so its Update isn't turned away as if something modal were still up.
    public func checkForBrewxPortUpdatesWithAlert() async {
        let result = await checkForBrewxPortUpdates()
        let text = SelfUpdateCopy.checkAlert(result, running: runningVersion)
        let alert = NSAlert()
        alert.messageText = text.title
        alert.informativeText = text.message
        // The buttons in the order the alert shows them, each with what it does.
        var buttons: [(title: String, action: @MainActor () -> Void)] = []
        if text.offer != nil { buttons.append((SelfUpdateCopy.update, { [self] in updateBrewxPort() })) }
        if case .available(let offer, _) = result {
            buttons.append((SelfUpdateCopy.notNow, {}))
            buttons.append((SelfUpdateCopy.whatsNew, { NSWorkspace.shared.open(offer.releasePage) }))
        } else {
            buttons.append((SelfUpdateCopy.ok, {}))
        }
        for button in buttons { alert.addButton(withTitle: button.title) }
        showingSelfUpdateCheckAlert = true
        let response = alert.runModal()
        showingSelfUpdateCheckAlert = false
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        if buttons.indices.contains(index) { buttons[index].action() }
    }
}
