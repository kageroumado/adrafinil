/// Single-flight gate for `FreeMilkMonitor` evaluations: requests that arrive while a run is in
/// flight coalesce into one trailing run, so file events and the sweep timer can never evaluate
/// concurrently.
public struct FreeMilkEvaluationGate: Sendable {
    private var isRunning = false
    private var hasTrailingRequest = false

    public init() {}

    /// Returns true when the caller should start running evaluations; while one is already running
    /// the request is folded into the single trailing run and this returns false.
    public mutating func request() -> Bool {
        if isRunning {
            hasTrailingRequest = true
            return false
        }
        isRunning = true
        return true
    }

    /// Called when one evaluation finishes. Returns true when a trailing request arrived, meaning
    /// the runner should evaluate once more; otherwise marks the gate idle.
    public mutating func finishRun() -> Bool {
        if hasTrailingRequest {
            hasTrailingRequest = false
            return true
        }
        isRunning = false
        return false
    }
}
