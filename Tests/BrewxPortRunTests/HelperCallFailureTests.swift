import Foundation
import Security
import Testing
@testable import BrewxPortCore
@testable import BrewxPortRun

@Suite struct HelperCallFailureTests {
    static func xpc(_ code: Int, underlying: NSError? = nil) -> NSError {
        NSError(domain: NSCocoaErrorDomain, code: code,
                userInfo: underlying.map { [NSUnderlyingErrorKey: $0] } ?? [:])
    }

    @Test func codeSigningRequirementFailureIsCodeSigning() {
        #expect(HelperCallFailure.of(Self.xpc(NSXPCConnectionCodeSigningRequirementFailure)) == .codeSigning)
        // An invalidated connection that says why: the helper's code is gone (errSecCSNoSuchCode, the VM's -67065).
        let gone = NSError(domain: NSOSStatusErrorDomain, code: Int(errSecCSNoSuchCode))
        #expect(HelperCallFailure.of(Self.xpc(NSXPCConnectionInvalid, underlying: gone)) == .codeSigning)
        #expect(HelperCallFailure.of(Self.xpc(NSXPCConnectionInterrupted, underlying: gone)) == .codeSigning)
    }

    /// A helper from version 3 on refuses the connection while it exits: that's an invalidated or interrupted
    /// connection.
    @Test func interruptedOrInvalidIsConnectionLost() {
        #expect(HelperCallFailure.of(Self.xpc(NSXPCConnectionInterrupted)) == .connectionLost)
        #expect(HelperCallFailure.of(Self.xpc(NSXPCConnectionInvalid)) == .connectionLost)
    }

    @Test func anythingElseIsOther() {
        #expect(HelperCallFailure.of(HelperError.notAuthorized) == .other)
        #expect(HelperCallFailure.of(CallTimedOut(timeout: .seconds(5))) == .other)
        #expect(HelperCallFailure.of(Self.xpc(NSXPCConnectionReplyInvalid)) == .other)
        #expect(HelperCallFailure.of(NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))) == .other)
        #expect(HelperCallFailure.of(NSError(domain: NSOSStatusErrorDomain, code: NSXPCConnectionInvalid)) == .other)
    }

    /// What the log shows: the domain and code, and the underlying error's, so a VM round can tell which it was.
    @Test func summaryNamesDomainAndCode() {
        let gone = NSError(domain: NSOSStatusErrorDomain, code: Int(errSecCSNoSuchCode))
        let summary = HelperCallFailure.summary(of: Self.xpc(NSXPCConnectionInvalid, underlying: gone))
        #expect(summary.contains("\(NSCocoaErrorDomain) \(NSXPCConnectionInvalid)"))
        #expect(summary.contains("\(NSOSStatusErrorDomain) \(errSecCSNoSuchCode)"))
        let plain = HelperCallFailure.summary(of: Self.xpc(NSXPCConnectionCodeSigningRequirementFailure))
        #expect(plain.contains("\(NSCocoaErrorDomain) \(NSXPCConnectionCodeSigningRequirementFailure)"))
    }

    /// The screen shows the error's own text, never "(BrewxPort.LiveHelperError error 1.)" (VM, 2026-12-06).
    @Test func liveHelperErrorShowsItsOwnText() {
        let outOfDate: any Error = LiveHelperError(description: "BrewxPort's helper is out of date. Click Check again.")
        #expect(outOfDate.localizedDescription == "BrewxPort's helper is out of date. Click Check again.")
        let xpc = NSError(domain: NSCocoaErrorDomain, code: NSXPCConnectionCodeSigningRequirementFailure,
                          userInfo: [NSLocalizedDescriptionKey: "The code signature requirement failed."])
        let unreachable: any Error = LiveHelperError.unreachable(xpc)
        #expect(unreachable.localizedDescription
                == "Couldn't reach BrewxPort's helper: The code signature requirement failed.")
        #expect(!unreachable.localizedDescription.contains("LiveHelperError"))
        #expect(HelperCallFailure.of(unreachable) == .codeSigning)
        #expect(HelperCallFailure.of(LiveHelperError.unreachable(Self.xpc(NSXPCConnectionInvalid))) == .connectionLost)
        // A refusal the helper sent says nothing about the connection.
        #expect(HelperCallFailure.of(outOfDate) == .other)
    }
}
