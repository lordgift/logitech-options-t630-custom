import Foundation

/// Estimates how long the T630's remaining battery will last from its past percent drops.
///
/// The T630 only reports a single battery percent (HID input report 3), often in coarse steps
/// (e.g. 5% or 10%) with occasional small upward bounces. We record each new low in the current
/// discharge cycle in `UserDefaults`, compute a wall-clock drain rate (% per hour), and keep an
/// exponential moving average across charge cycles so the estimate is ready right after a charge.
final class BatteryEstimate {
    /// A rise of at least this many percentage points above the cycle's lowest reading counts as charging.
    static let chargeJump = 4
    /// Ignore drain rates outside 0.05–25 %/hour (~83 days down to ~4 hours for a full charge).
    static let minRate = 0.05
    static let maxRate = 25.0

    struct Sample: Codable, Equatable {
        var time: Double  // seconds since 1970
        var level: Int    // 0...100
    }

    struct State: Codable, Equatable {
        /// First reading of the current discharge cycle, followed by each new lower level reached.
        var samples: [Sample] = []
        /// Drain rate (% per hour) learned from earlier discharge cycles.
        var savedRate: Double?
        /// Typical percentage step between consecutive drops.
        var stepSize: Double?
    }

    private let defaults: UserDefaults
    private let key: String
    private(set) var state: State

    init(defaults: UserDefaults = .standard, key: String = "batteryEstimate") {
        self.defaults = defaults
        self.key = key
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode(State.self, from: data) {
            state = decoded
        } else {
            state = State()
        }
    }

    /// Records a battery reading (0...100). Persists only when the tracked state changes.
    func record(level rawLevel: Int, at now: Date = Date()) {
        let level = min(max(rawLevel, 0), 100)
        let t = now.timeIntervalSince1970

        guard let last = state.samples.last else {
            state.samples = [Sample(time: t, level: level)]
            save()
            return
        }

        if level < last.level {
            guard t >= last.time else { return }
            let drop = Double(last.level - level)
            state.stepSize = state.stepSize.map { $0 * 0.7 + drop * 0.3 } ?? drop
            state.samples.append(Sample(time: t, level: level))
            save()
        } else if state.samples.count == 1, level > last.level {
            // Still climbing before the first drop (e.g. plugged in and charging up).
            state.samples[0] = Sample(time: t, level: level)
            save()
        } else if level >= last.level + Self.chargeJump {
            // Charged: fold the finished discharge cycle into `savedRate`, then start a new cycle.
            if let finished = currentCycleRate(minDrop: 10, minHours: 2) {
                state.savedRate = state.savedRate.map { $0 * 0.4 + finished.rate * 0.6 } ?? finished.rate
            }
            state.samples = [Sample(time: t, level: level)]
            save()
        }
        // Same level or minor upward voltage bounce (< chargeJump): leave the cycle untouched.
    }

    /// Formatted remaining time such as `"~2d 4h left"`, or nil until there is enough history.
    func remaining(at level: Int, now: Date = Date()) -> String? {
        guard let hours = remainingHours(at: level, now: now) else { return nil }
        return Self.format(hours: hours)
    }

    /// Estimated remaining hours, or nil if unknown (or battery is at 0%).
    func remainingHours(at level: Int, now: Date = Date()) -> Double? {
        guard level > 0, let rate = effectiveRate() else { return nil }
        let baseHours = Double(level) / rate
        // Between reported drops, count down within the current step so the estimate ticks smoothly.
        if state.samples.count >= 2, let last = state.samples.last, level <= last.level {
            let elapsedHours = max(0, now.timeIntervalSince1970 - last.time) / 3600
            let step = min(Double(level), state.stepSize ?? 5.0)
            let maxInStep = (step / rate) * 0.9
            return max(0, baseHours - min(elapsedHours, maxInStep))
        }
        return baseHours
    }

    /// Effective drain rate in % per hour, blending the current cycle with `savedRate`.
    func effectiveRate() -> Double? {
        let cycle = currentCycleRate(minDrop: 1, minHours: 0.5)
        switch (cycle, state.savedRate) {
        case let (cycle?, saved?):
            // Ramp the current cycle's weight up over 24 h so a daytime-only burst doesn't swing the estimate.
            let weight = min(0.8, cycle.hours / 24.0)
            return saved * (1 - weight) + cycle.rate * weight
        case let (cycle?, nil):
            return cycle.rate
        case let (nil, saved?):
            return saved
        case (nil, nil):
            return nil
        }
    }

    /// Drain rate (% per hour) and span (hours) of the current discharge cycle.
    private func currentCycleRate(minDrop: Double, minHours: Double) -> (rate: Double, hours: Double)? {
        let start: Sample
        let end: Sample
        let requiredDrop: Double
        let requiredHours: Double

        if state.samples.count >= 3 {
            // Skip samples[0], which may have been recorded mid-step when the app started or after a charge.
            start = state.samples[1]
            end = state.samples[state.samples.count - 1]
            requiredDrop = minDrop
            requiredHours = minHours
        } else if state.samples.count == 2 {
            // Only one drop so far: require a meaningful span so a quick mid-step drop doesn't skew the rate.
            start = state.samples[0]
            end = state.samples[1]
            requiredDrop = max(minDrop, 5)
            requiredHours = max(minHours, 2)
        } else {
            return nil
        }

        let drop = Double(start.level - end.level)
        let hours = (end.time - start.time) / 3600
        guard drop >= requiredDrop, hours >= requiredHours else { return nil }
        let rate = drop / hours
        guard (Self.minRate...Self.maxRate).contains(rate) else { return nil }
        return (rate, hours)
    }

    /// Formats hours as `"~2d 4h left"`, `"~2d left"`, `"~14h left"`, or `"~<1h left"`.
    static func format(hours: Double) -> String {
        let total = Int(hours.rounded())
        if total < 1 { return "~<1h left" }
        if total < 24 { return "~\(total)h left" }
        let days = total / 24
        let rem = total % 24
        return rem == 0 ? "~\(days)d left" : "~\(days)d \(rem)h left"
    }

    private func save() {
        if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: key)
        }
    }
}
