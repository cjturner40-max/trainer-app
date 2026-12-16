import Foundation

// Pure rules with no Bluetooth, audio or screen code, so the cloud build can test them.

/// Every wattage sent to the trainer passes through here.
enum Safety {
    static let floor = 50, ceiling = 200      // watts; same limits as the web test page
    static let step = 10                      // climbs at most this much per second
    static let minCadence = 50.0              // no climbing below this cadence

    static func clamp(_ watts: Int, trainerMin: Int = 0, trainerMax: Int = ceiling) -> Int {
        min(ceiling, trainerMax, max(floor, trainerMin, watts))
    }

    /// The next wattage on the way to `goal`. Drops happen at once; climbs need pedaling.
    /// Returns nil when there is nothing to send.
    static func next(from current: Int?, to goal: Int, cadence: Double?) -> Int? {
        guard let current else { return min(goal, clamp(floor)) }
        if goal == current { return nil }
        if goal < current { return goal }
        guard let cadence, cadence >= minCadence else { return nil }
        return min(goal, current + step)
    }
}

/// Bytes sent to and read from the trainer (Bluetooth FTMS standard).
enum FTMS {
    static let requestControl = Data([0x00]), start = Data([0x07])
    /// Simulation mode on a flat road: this is what releases ERG resistance.
    static let release = Data([0x11, 0, 0, 0, 0, 40, 51])

    static func setPower(_ watts: Int) -> Data {
        let v = UInt16(bitPattern: Int16(watts))
        return Data([0x05, UInt8(v & 0xFF), UInt8(v >> 8)])
    }

    static func int16(_ d: Data, _ offset: Int) -> Int? {
        let b = [UInt8](d)
        guard offset >= 0, offset + 2 <= b.count else { return nil }
        return Int(Int16(bitPattern: UInt16(b[offset]) | UInt16(b[offset + 1]) << 8))
    }

    /// Cadence and power from an Indoor Bike Data message.
    static func bike(_ d: Data) -> (cadence: Double?, power: Int?) {
        guard let raw = int16(d, 0) else { return (nil, nil) }
        let flags = UInt16(bitPattern: Int16(raw))
        func on(_ n: Int) -> Bool { flags >> n & 1 == 1 }
        // Fields before power, in order. Speed is present when bit 0 is OFF.
        func offsets(_ resistanceSize: Int) -> (cadence: Int?, power: Int?, total: Int) {
            let fields: [(Bool, Int)] = [(!on(0), 2), (on(1), 2), (on(2), 2), (on(3), 2), (on(4), 3), (on(5), resistanceSize), (on(6), 2),
                                         (on(7), 2), (on(8), 5), (on(9), 1), (on(10), 1), (on(11), 2), (on(12), 2)]
            var o = 2, cadence: Int?, power: Int?
            for (i, f) in fields.enumerated() where f.0 {
                if i == 2 { cadence = o }
                if i == 6 { power = o }
                o += f.1
            }
            return (cadence, power, o)
        }
        // Versions of the standard disagree on the resistance field's size, so go by the message length.
        var at = offsets(2)
        if at.total != d.count, offsets(1).total == d.count { at = offsets(1) }
        let cadence = at.cadence.flatMap { int16(d, $0) }.map { Double(UInt16(bitPattern: Int16($0))) / 2 }
        return (cadence, at.power.flatMap { int16(d, $0) })
    }
}

enum Command: Equatable {
    case addTime(Int)        // seconds
    case nextStep
    case watts(Int)          // change, not a target

    var name: String {
        switch self {
        case .addTime(let s): return s % 60 == 0 ? "+\(s / 60) min" : "+\(s) sec"
        case .nextStep: return "Next step"
        case .watts(let w): return w > 0 ? "+\(w) W" : "\(w) W"
        }
    }
}

/// Turns heard words into a command. There is deliberately no voice STOP: that stays a button.
enum Parser {
    static let wake = "trainer"
    static let hints = ["one more minute", "two more minutes", "five more minutes", "thirty more seconds", "another minute",
                        "next step", "next set", "call it now", "ten watts more", "ten watts less", "trainer"]
    private static let numbers = ["a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "ten": 10,
                                  "fifteen": 15, "twenty": 20, "thirty": 30, "forty": 40, "forty-five": 45, "sixty": 60, "ninety": 90]

    static func parse(_ heard: String, needsWake: Bool) -> Command? {
        var text = heard.lowercased().replacingOccurrences(of: "[^a-z0-9 -]", with: " ", options: .regularExpression)
            .split(separator: " ").joined(separator: " ").replacingOccurrences(of: "forty five", with: "45")
        if needsWake {
            guard let r = text.range(of: wake, options: .backwards) else { return nil }
            text = String(text[r.upperBound...])
        }
        if match(text, "\\b(next step|next set|call it now)\\b") != nil { return .nextStep }
        let time = match(text, "\\b([a-z0-9-]+) more (minute|second)s?\\b") ?? match(text, "\\banother ([a-z0-9-]+) (minute|second)s?\\b")
        if let m = time, let n = number(m[1]) {
            let s = m[2] == "minute" ? n * 60 : n
            return (5...600).contains(s) ? .addTime(s) : nil
        }
        if match(text, "\\banother minute\\b") != nil { return .addTime(60) }
        if let m = match(text, "\\b(?:ten|10) (?:watts?|what s|w) (more|less)\\b") { return .watts(m[1] == "more" ? 10 : -10) }
        return nil
    }

    private static func number(_ s: String) -> Int? { Int(s) ?? numbers[s] }

    private static func match(_ text: String, _ pattern: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.matches(in: text, range: NSRange(text.startIndex..., in: text)).last else { return nil }
        return (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: text).map { String(text[$0]) } ?? "" }
    }
}

/// A short practice ride, just enough to try commands on.
struct Ride {
    struct Step: Equatable { var name: String; var watts: Int; var seconds: Double }
    static let late = 10.0     // "one more minute" this early in a step means the step that just ended

    var steps = [Step(name: "Warm-up", watts: 80, seconds: 180), Step(name: "Set 1", watts: 120, seconds: 180), Step(name: "Recovery", watts: 80, seconds: 60),
                 Step(name: "Set 2", watts: 120, seconds: 180), Step(name: "Cool-down", watts: 80, seconds: 180)]
    var index = 0, elapsed = 0.0
    var step: Step { steps[index] }
    var left: Double { max(0, step.seconds - elapsed) }
    var isLast: Bool { index == steps.count - 1 }

    /// Moves the clock on. Returns true when the step changed.
    mutating func tick(_ dt: Double) -> Bool {
        elapsed += dt
        if isLast { elapsed = min(elapsed, step.seconds) }
        guard elapsed >= step.seconds, !isLast else { return false }
        elapsed -= step.seconds
        index += 1
        return true
    }

    /// `ago` is how long before now the rider started speaking, so the command lands on the step they meant.
    mutating func apply(_ c: Command, ago: Double = 0) -> String {
        switch c {
        case .addTime(let s):
            let spokenAt = elapsed - ago
            if index > 0, spokenAt < Ride.late {
                index -= 1
                steps[index].seconds += Double(s)
                elapsed = steps[index].seconds - Double(s)
                return "\(c.name), back to \(step.name)"
            }
            steps[index].seconds += Double(s)
            return "\(c.name) on \(step.name)"
        case .nextStep:
            guard !isLast else { return "Already on the last step" }
            index += 1; elapsed = 0
            return "Moved to \(step.name)"
        case .watts(let w):
            steps[index].watts = Safety.clamp(step.watts + w)
            return "\(step.name) is now \(step.watts) W"
        }
    }
}
