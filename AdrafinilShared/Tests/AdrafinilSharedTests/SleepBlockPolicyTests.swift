import Foundation
import Testing
@testable import AdrafinilShared

@Suite("SleepBlockPolicy")
struct SleepBlockPolicyTests {
    /// Models the real idle assertion: `acquire()` is idempotent (the production conformer guards
    /// on a non-zero assertion id), so a double-acquire holds exactly one assertion.
    final class FakeIdle: IdleSleepAsserting {
        private(set) var isHeld = false
        private(set) var acquireCount = 0
        private(set) var releaseCount = 0
        func acquire() {
            guard !isHeld else { return }
            acquireCount += 1
            isHeld = true
        }
        func release() {
            guard isHeld else { return }
            releaseCount += 1
            isHeld = false
        }
    }

    /// Models the machine-wide `SleepDisabled` flag: `flag` is what `isDisabled()` reads back, and
    /// tests set it directly to stand in for another tool (Amphetamine) writing it.
    final class FakeClamshell: ClamshellSleepControlling {
        struct Boom: Error {}
        private(set) var calls: [Bool] = []
        var flag: Bool? = false
        /// When set, `setDisabled(throwOn)` throws.
        var throwOn: Bool?
        func isDisabled() -> Bool? {
            flag
        }

        func setDisabled(_ disabled: Bool) throws {
            if let throwOn, throwOn == disabled { throw Boom() }
            calls.append(disabled)
            flag = disabled
        }
    }

    @Test
    func `init clears any stale clamshell block (crash recovery)`() {
        let idle = FakeIdle(), clam = FakeClamshell()
        let policy = SleepBlockPolicy(idle: idle, clamshell: clam)
        #expect(clam.calls == [false])
        #expect(!policy.isBlocked)
        #expect(!idle.isHeld)
    }

    @Test
    func `set(true) acquires the idle assertion and disables clamshell sleep`() throws {
        let idle = FakeIdle(), clam = FakeClamshell()
        let policy = SleepBlockPolicy(idle: idle, clamshell: clam)
        try policy.set(blocked: true)
        #expect(idle.acquireCount == 1)
        #expect(idle.isHeld)
        #expect(clam.calls == [false, true]) // init-clear, then block
        #expect(policy.isBlocked)
    }

    @Test
    func `set(false) releases the idle assertion and clears clamshell sleep`() throws {
        let idle = FakeIdle(), clam = FakeClamshell()
        let policy = SleepBlockPolicy(idle: idle, clamshell: clam)
        try policy.set(blocked: true)
        try policy.set(blocked: false)
        #expect(idle.releaseCount == 1)
        #expect(!idle.isHeld)
        #expect(clam.calls == [false, true, false])
        #expect(!policy.isBlocked)
    }

    @Test
    func `repeated set(true) re-asserts clamshell but does not double-acquire the assertion`() throws {
        let idle = FakeIdle(), clam = FakeClamshell()
        let policy = SleepBlockPolicy(idle: idle, clamshell: clam)
        try policy.set(blocked: true)
        try policy.set(blocked: true)
        #expect(idle.acquireCount == 1) // idempotent acquire
        #expect(clam.calls == [false, true, true]) // clamshell re-asserted (wake recovery)
        #expect(policy.isBlocked)
    }

    @Test
    func `a clamshell failure while blocking propagates`() {
        let idle = FakeIdle(), clam = FakeClamshell()
        let policy = SleepBlockPolicy(idle: idle, clamshell: clam)
        clam.throwOn = true
        #expect(throws: FakeClamshell.Boom.self) {
            try policy.set(blocked: true)
        }
        #expect(!policy.isBlocked) // block did not complete
        #expect(idle.isHeld) // but the idle assertion was already acquired (matches original)
    }

    @Test
    func `a clamshell failure while unblocking is swallowed (best-effort clear)`() throws {
        let idle = FakeIdle(), clam = FakeClamshell()
        let policy = SleepBlockPolicy(idle: idle, clamshell: clam)
        try policy.set(blocked: true)
        clam.throwOn = false
        try policy.set(blocked: false) // must not throw
        #expect(!policy.isBlocked)
        #expect(!idle.isHeld)
    }

    @Test
    func `a block another tool set before the period is left in place on release`() throws {
        let idle = FakeIdle(), clam = FakeClamshell()
        let policy = SleepBlockPolicy(idle: idle, clamshell: clam)
        clam.flag = true // Amphetamine's closed-display mode
        try policy.set(blocked: true)
        try policy.set(blocked: true) // reconcile re-assert
        try policy.set(blocked: false)
        #expect(clam.calls == [false, true, true])
        #expect(clam.flag == true)
        #expect(!idle.isHeld)
    }

    @Test
    func `the block becomes Adrafinil's to clear once the other tool lets go mid-period`() throws {
        let idle = FakeIdle(), clam = FakeClamshell()
        let policy = SleepBlockPolicy(idle: idle, clamshell: clam)
        clam.flag = true
        try policy.set(blocked: true)
        clam.flag = false // the other tool ends its session
        try policy.set(blocked: true) // re-assert sets it again, now as Adrafinil's
        try policy.set(blocked: false)
        #expect(clam.calls == [false, true, true, false])
        #expect(clam.flag == false)
    }

    @Test
    func `ownership is decided per blocking period`() throws {
        let idle = FakeIdle(), clam = FakeClamshell()
        let policy = SleepBlockPolicy(idle: idle, clamshell: clam)
        clam.flag = true
        try policy.set(blocked: true)
        try policy.set(blocked: false)
        clam.flag = false // the other tool is gone before the next period
        try policy.set(blocked: true)
        try policy.set(blocked: false)
        #expect(clam.flag == false)
    }

    @Test
    func `an unreadable flag counts as Adrafinil's, so release still clears it`() throws {
        let idle = FakeIdle(), clam = FakeClamshell()
        let policy = SleepBlockPolicy(idle: idle, clamshell: clam)
        clam.flag = nil
        try policy.set(blocked: true)
        try policy.set(blocked: false)
        #expect(clam.calls == [false, true, false])
    }

    @Test
    func `a failed clear stays Adrafinil's, so a repeated unblock retries it`() throws {
        let idle = FakeIdle(), clam = FakeClamshell()
        let policy = SleepBlockPolicy(idle: idle, clamshell: clam)
        try policy.set(blocked: true)
        clam.throwOn = false
        try policy.set(blocked: false)
        #expect(!policy.isBlocked)
        #expect(clam.flag == true)

        clam.throwOn = nil
        try policy.set(blocked: false)
        #expect(clam.flag == false)
    }

    @Test
    func `a failed clear stays Adrafinil's, so the next blocking period clears it`() throws {
        let idle = FakeIdle(), clam = FakeClamshell()
        let policy = SleepBlockPolicy(idle: idle, clamshell: clam)
        try policy.set(blocked: true)
        clam.throwOn = false
        try policy.set(blocked: false)
        #expect(clam.flag == true)

        clam.throwOn = nil
        try policy.set(blocked: true)
        try policy.set(blocked: false)
        #expect(clam.flag == false)
    }

    @Test
    func `set(false) outside a blocking period leaves another tool's block alone`() throws {
        let idle = FakeIdle(), clam = FakeClamshell()
        let policy = SleepBlockPolicy(idle: idle, clamshell: clam)
        clam.flag = true
        try policy.set(blocked: false) // daemon startup sync with nothing held
        #expect(clam.calls == [false])
        #expect(clam.flag == true)
    }
}

@Suite("SleepDisabledParser")
struct SleepDisabledParserTests {
    @Test
    func `reads SleepDisabled 1 from the system-wide section`() {
        let output = "System-wide power settings:\n SleepDisabled\t\t1\nCurrently in use:\n standby              0\n"
        #expect(SleepDisabledParser.isDisabled(pmsetOutput: output))
    }

    @Test
    func `reads SleepDisabled 0`() {
        let output = "System-wide power settings:\n SleepDisabled\t\t0\nCurrently in use:\n"
        #expect(!SleepDisabledParser.isDisabled(pmsetOutput: output))
    }

    @Test
    func `a missing SleepDisabled line means the flag is clear`() {
        let output = "System-wide power settings:\nCurrently in use:\n standby              0\n sleep                0 (sleep prevented by coreaudiod)\n"
        #expect(!SleepDisabledParser.isDisabled(pmsetOutput: output))
    }
}
