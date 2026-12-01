import Foundation

/// Holds and releases the idle-system-sleep assertion — the standard, reference-counted
/// `IOPMAssertion` (`kIOPMAssertPreventUserIdleSystemSleep`). Stateful: it tracks whether the
/// assertion is currently held, so a repeated `acquire()` is a no-op.
public protocol IdleSleepAsserting: AnyObject {
    var isHeld: Bool { get }
    func acquire()
    func release()
}

/// Reads, applies and clears the global clamshell-sleep block — the `SleepDisabled` power setting
/// (`pmset -a disablesleep`). Throwing because the underlying mechanism can fail.
public protocol ClamshellSleepControlling: AnyObject {
    /// The current `SleepDisabled` value, or `nil` when it can't be read.
    func isDisabled() -> Bool?
    func setDisabled(_ disabled: Bool) throws
}

/// The compose / idempotence / crash-recovery logic for keeping the Mac awake, independent of the
/// concrete IOKit and `pmset` mechanisms (which live behind `IdleSleepAsserting` and
/// `ClamshellSleepControlling`). This is the policy worth testing; the conformers are the
/// untestable API boundary.
///
/// On construction it clears any stale clamshell block left by a prior — possibly crashed —
/// instance: `disablesleep` persists across process death and reboot until explicitly cleared.
///
/// `set(blocked:)` is deliberately **not** short-circuited on an unchanged value: a repeated
/// `set(true)` re-asserts the clamshell block, which the daemon relies on to recover after a
/// sleep/wake transition. Every step is idempotent. An error applying the block propagates (the
/// XPC layer surfaces it); an error *clearing* the block on unblock is swallowed (best-effort —
/// the conformer logs its own failure).
///
/// `SleepDisabled` is one machine-wide flag that other tools set too (Amphetamine's closed-display
/// mode runs `pmset -a disablesleep 1`). Unblocking clears it only when this policy turned it on:
/// a `set(true)` that finds it already set leaves it to the other tool, and re-checks on every
/// re-assert, so the block becomes Adrafinil's to clear once the other tool lets go. An unreadable
/// flag counts as Adrafinil's, so a block Adrafinil applied is never left behind.
public final class SleepBlockPolicy {
    public private(set) var isBlocked = false

    /// Whether the clamshell block is Adrafinil's to clear: `false` while another tool had already
    /// set `SleepDisabled`, `nil` once a blocking period has ended and its block is cleared.
    private var ownsClamshellBlock: Bool?

    private let idle: IdleSleepAsserting
    private let clamshell: ClamshellSleepControlling

    public init(idle: IdleSleepAsserting, clamshell: ClamshellSleepControlling) {
        self.idle = idle
        self.clamshell = clamshell
        // Crash recovery: clear any stale clamshell block from a prior instance.
        try? clamshell.setDisabled(false)
    }

    public func set(blocked: Bool) throws {
        if blocked {
            // Keep the idle assertion even if the clamshell block throws: partial protection (idle
            // sleep still blocked) serves the app's purpose better than rolling back to none, and the
            // daemon re-issues `set(true)` on its next reconcile — every step is idempotent, so the
            // clamshell block is retried while the idle assertion stays continuously held. The error
            // propagates so the daemon knows the block isn't yet complete.
            idle.acquire()
            // Once the block is Adrafinil's the flag reads back as its own `1`, so stop asking.
            if ownsClamshellBlock != true {
                ownsClamshellBlock = clamshell.isDisabled() != true
            }
            try clamshell.setDisabled(true)
        } else {
            idle.release()
            // A clear that fails leaves the flag set and still Adrafinil's: keeping the ownership
            // makes the next unblock retry it, and the next blocking period clear it on release.
            if ownsClamshellBlock == true, (try? clamshell.setDisabled(false)) == nil {
                isBlocked = false
                return
            }
            ownsClamshellBlock = nil
        }
        isBlocked = blocked
    }
}
