import Testing
@testable import AdrafinilShared

@Suite("ThermalCutoutEvaluator")
struct ThermalCutoutTests {
    private let e = ThermalCutoutEvaluator()

    @Test
    func `fires when enabled, lid closed, blocking, and at/over threshold`() {
        #expect(e.shouldCutout(temperatureCelsius: 85, thresholdCelsius: 80, enabled: true, lidClosed: true, isBlocking: true))
    }

    @Test
    func `temperature exactly at threshold fires`() {
        #expect(e.shouldCutout(temperatureCelsius: 80, thresholdCelsius: 80, enabled: true, lidClosed: true, isBlocking: true))
    }

    @Test
    func `below threshold does not fire`() {
        #expect(!e.shouldCutout(temperatureCelsius: 79.9, thresholdCelsius: 80, enabled: true, lidClosed: true, isBlocking: true))
    }

    @Test
    func `each gate individually closed suppresses the cutout even when scorching`() {
        #expect(!e.shouldCutout(temperatureCelsius: 99, thresholdCelsius: 80, enabled: false, lidClosed: true, isBlocking: true))
        #expect(!e.shouldCutout(temperatureCelsius: 99, thresholdCelsius: 80, enabled: true, lidClosed: false, isBlocking: true))
        #expect(!e.shouldCutout(temperatureCelsius: 99, thresholdCelsius: 80, enabled: true, lidClosed: true, isBlocking: false))
    }
}

@Suite("ThermalCutoutDebouncer")
struct ThermalCutoutDebouncerTests {
    /// Feeds `readings` to `debouncer` in order and returns whether each one fired the cutout.
    private func fired(_ debouncer: inout ThermalCutoutDebouncer, _ readings: [Bool]) -> [Bool] {
        readings.map { debouncer.record(qualifies: $0) }
    }

    @Test
    func `fires on the fourth qualifying reading in a row by default, never on the first`() {
        var d = ThermalCutoutDebouncer()
        #expect(d.requiredReadings == 4)
        #expect(fired(&d, [true, true, true, true]) == [false, false, false, true])
    }

    @Test
    func `a reading that does not qualify restarts the count`() {
        var d = ThermalCutoutDebouncer(requiredReadings: 3)
        // The third reading cooled below the threshold (or the lid opened).
        #expect(fired(&d, [true, true, false, true, true, true]) == [false, false, false, false, false, true])
    }

    @Test
    func `firing restarts the count`() {
        var d = ThermalCutoutDebouncer(requiredReadings: 2)
        #expect(fired(&d, [true, true]) == [false, true])
        #expect(d.consecutiveReadings == 0)
        #expect(fired(&d, [true]) == [false])
    }

    @Test
    func `reset clears a partial count`() {
        var d = ThermalCutoutDebouncer(requiredReadings: 2)
        _ = fired(&d, [true])
        d.reset()
        #expect(fired(&d, [true]) == [false])
    }

    @Test
    func `a Mac that closes hot from open-lid work and then cools is never cut off`() {
        let e = ThermalCutoutEvaluator()
        var d = ThermalCutoutDebouncer()
        let readings: [(temp: Double, lidClosed: Bool)] = [
            (90, false), (92, false), (88, false), (91, false), (90, false), // busy, lid open
            (82, true), (81, true), // just after the lid closes
            (79, true), (78, true), (76, true), // cooling in the bag
        ]
        let verdicts = readings.map {
            e.shouldCutout(temperatureCelsius: $0.temp, thresholdCelsius: 80, enabled: true, lidClosed: $0.lidClosed, isBlocking: true)
        }
        #expect(!fired(&d, verdicts).contains(true))
    }

    @Test
    func `a required count below one is treated as one`() {
        var d = ThermalCutoutDebouncer(requiredReadings: 0)
        #expect(fired(&d, [true]) == [true])
    }
}
