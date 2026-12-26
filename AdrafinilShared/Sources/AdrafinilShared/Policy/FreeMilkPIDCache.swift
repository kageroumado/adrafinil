import Darwin

/// Caches the running FreeMilk PID across monitor evaluations. A positive cached PID is verified
/// with `kill(pid, 0)` (or EPERM, for a process we cannot signal) before reuse; only a dead or
/// missing cache triggers the process-table scan.
public struct FreeMilkPIDCache: Sendable {
    private var cachedPID: pid_t = -1

    public init() {}

    public mutating func currentPID(
        alive: (pid_t) -> Bool,
        scan: () -> pid_t,
    ) -> pid_t {
        if cachedPID > 0, alive(cachedPID) {
            return cachedPID
        }
        cachedPID = scan()
        return cachedPID
    }
}
