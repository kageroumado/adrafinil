import Foundation

/// Decides whether the thermal cutout should fire. Pure.
///
/// The cutout force-releases all assertions so a bag-bound, lid-closed Mac can't cook itself. It
/// fires **only** while Adrafinil is actively keeping the Mac awake with the lid closed — lid-open
/// thermals are macOS's problem, and with zero assertions there is nothing to cut out.
public struct ThermalCutoutEvaluator {
    public init() {}

    public func shouldCutout(
        temperatureCelsius: Double,
        thresholdCelsius: Double,
        enabled: Bool,
        lidClosed: Bool,
        isBlocking: Bool,
    ) -> Bool {
        guard enabled, lidClosed, isBlocking else { return false }
        return temperatureCelsius >= thresholdCelsius
    }
}

/// Requires the thermal cutout's condition to hold for several readings in a row before it fires.
///
/// A busy Mac often runs above the threshold with the lid open, so a single reading taken just
/// after the lid closes says nothing about heat building up in a bag. Any reading that doesn't
/// qualify (below the threshold, lid open, nothing held) restarts the count.
public struct ThermalCutoutDebouncer {
    /// Four readings at the daemon's 15-second poll: the condition holds for 45 seconds.
    public static let defaultRequiredReadings = 4

    public let requiredReadings: Int
    public private(set) var consecutiveReadings = 0

    public init(requiredReadings: Int = Self.defaultRequiredReadings) {
        self.requiredReadings = max(1, requiredReadings)
    }

    /// Records one reading's `ThermalCutoutEvaluator` verdict and returns whether the cutout
    /// should fire now. Firing restarts the count.
    public mutating func record(qualifies: Bool) -> Bool {
        guard qualifies else {
            consecutiveReadings = 0
            return false
        }
        consecutiveReadings += 1
        guard consecutiveReadings >= requiredReadings else { return false }
        consecutiveReadings = 0
        return true
    }

    public mutating func reset() {
        consecutiveReadings = 0
    }
}
