import Foundation
import IOKit.pwr_mgt
import Testing
@testable import Ghostty

@Suite
struct KeepAwakeTests {
    /// The policy as a reference, since `#expect` can't call mutating methods.
    private final class Policy {
        private var policy = KeepAwakePolicy()

        func holds(_ mode: KeepAwakeMode, work: Bool, at now: Date) -> Bool {
            policy.shouldHold(mode: mode, hasWork: work, now: now)
        }
    }

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func offNeverHolds() {
        let policy = Policy()
        #expect(!policy.holds(.off, work: true, at: start))
    }

    @Test func untilTurnedOffHoldsWithoutWork() {
        let policy = Policy()
        #expect(policy.holds(.on, work: false, at: start))
    }

    @Test func holdsWhileWorkingAndLetsGoAfterAPause() {
        let policy = Policy()
        #expect(!policy.holds(.agents, work: false, at: start))
        #expect(policy.holds(.agents, work: true, at: start))
        #expect(policy.holds(.agents, work: false, at: start + 20))
        #expect(!policy.holds(.agents, work: false, at: start + 40))
        // It doesn't come back on its own.
        #expect(!policy.holds(.agents, work: false, at: start + 41))
    }

    @Test func turningItOffForgetsEarlierWork() {
        let policy = Policy()
        #expect(policy.holds(.jobs, work: true, at: start))
        #expect(!policy.holds(.off, work: false, at: start + 1))
        #expect(!policy.holds(.jobs, work: false, at: start + 2))
    }

    @Test func aClockSetBackDoesNotHoldForever() {
        let policy = Policy()
        #expect(policy.holds(.jobs, work: true, at: start))
        #expect(!policy.holds(.jobs, work: false, at: start - 3600))
    }

    @Test func programsWaitingForInputAreNotJobs() {
        #expect(!KeepAwakePolicy.isJob(arguments: ["/opt/homebrew/bin/nvim", "notes.md"]))
        #expect(!KeepAwakePolicy.isJob(arguments: ["ssh", "vps1"]))
        #expect(!KeepAwakePolicy.isJob(arguments: ["-zsh"]))
        #expect(!KeepAwakePolicy.isJob(arguments: ["zsh", "-l"]))
        #expect(!KeepAwakePolicy.isJob(arguments: ["claude", "--resume"]))
    }

    @Test func buildsAndScriptsAreJobs() {
        #expect(KeepAwakePolicy.isJob(arguments: ["npm", "run", "dev"]))
        #expect(KeepAwakePolicy.isJob(arguments: ["/bin/bash", "scripts/release.sh"]))
        #expect(KeepAwakePolicy.isJob(arguments: ["zsh", "-c", "sleep 60"]))
        #expect(KeepAwakePolicy.isJob(arguments: []))
    }

    @Test func theAssertionIsTakenAndReleased() {
        let name = "Wisp test \(UUID().uuidString)"
        let assertion = SleepAssertion()
        #expect(assertion.hold(name))
        #expect(assertion.isHeld)
        #expect(Self.assertionNames().contains(name))
        assertion.release()
        #expect(!assertion.isHeld)
        #expect(!Self.assertionNames().contains(name))
    }

    @Test func aForgottenAssertionIsReleased() {
        let name = "Wisp test \(UUID().uuidString)"
        do {
            let assertion = SleepAssertion()
            assertion.hold(name)
        }
        #expect(!Self.assertionNames().contains(name))
    }

    /// The names of this process's power assertions, from macOS itself.
    private static func assertionNames() -> [String] {
        var result: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&result) == kIOReturnSuccess,
              let all = result?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return [] }
        return (all[NSNumber(value: getpid())] ?? []).compactMap { $0[kIOPMAssertionNameKey] as? String }
    }
}
