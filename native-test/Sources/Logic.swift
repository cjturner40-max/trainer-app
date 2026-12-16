import Foundation

// Pure rules with no Bluetooth, audio or screen code, so the cloud build can test them.

/// Every wattage sent to the trainer passes through here.
enum Safety {
    static let floor = 50, ceiling = 320      // watts; REVISIT: fine for an FTP of 230, too low for strong riders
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

/// Wattages as a share of FTP.
enum Power {
    static let easy = 0.70, recovery = 0.65, practiceSet = 0.75

    /// Rounded to 5 W and kept inside the safety limits.
    static func watts(_ share: Double, of ftp: Int) -> Int { Safety.clamp(Int((Double(ftp) * share / 5).rounded()) * 5) }
}

/// Sets that can be added by name. Ranges and lengths come from Chris's Cycling Power Zones sheet (column F), plus Threshold and 30/30.
enum NamedSet: String, CaseIterable {
    case sweetSpot = "Sweet Spot", hillRep = "Hill Rep", steadyState = "Steady State", threshold = "Threshold", vo2 = "VO2 Max", thirties = "30/30"

    /// Share of FTP. The target is the middle.
    var range: ClosedRange<Double> {
        switch self {
        case .sweetSpot: return 0.84...0.97
        case .hillRep: return 1.00...1.05
        case .steadyState: return 0.96...0.99
        case .threshold: return 0.95...1.05
        case .vo2: return 1.10...1.20
        case .thirties: return 1.20...1.40
        }
    }
    var on: Double { self == .steadyState ? 2400 : self == .vo2 ? 300 : self == .thirties ? 30 : 600 }      // seconds
    var off: Double { self == .thirties ? 30 : 300 }
    var reps: Int { self == .thirties ? 10 : 1 }
    func watts(ftp: Int) -> Int { Power.watts((range.lowerBound + range.upperBound) / 2, of: ftp) }

    /// How it may be written down after "add a".
    var phrase: String {
        switch self {
        case .sweetSpot: return "sweet spot"
        case .hillRep: return "hill (?:rep|rap|wrap|repeat)"
        case .steadyState: return "steady state"
        case .threshold: return "threshold"
        case .vo2: return "(?:v ?o|veo) ?(?:2|two|to|too)"
        case .thirties: return "(?:30[ -]?30|thirty[ -]thirty)"
        }
    }
}

enum Command: Equatable {
    case addTime(Int)        // seconds
    case nextStep, goBack
    case add(NamedSet)
    case rest(Int)           // seconds
    case watts(Int)          // change, not a target

    var name: String {
        func time(_ s: Int) -> String { s % 60 == 0 ? "\(s / 60) min" : "\(s) sec" }
        switch self {
        case .addTime(let s): return "+" + time(s)
        case .rest(let s): return "Break " + time(s)
        case .goBack: return "Go back"
        case .add(let s): return s.rawValue
        case .nextStep: return "Next step"
        case .watts(let w): return w > 0 ? "+\(w) W" : "\(w) W"
        }
    }
}

/// Turns heard words into a command. There is deliberately no voice STOP: that stays a button.
enum Parser {
    static let wake = "trainer"
    static let hints = ["one more minute", "two more minutes", "five more minutes", "thirty more seconds", "another minute",
                        "next step", "next set", "call it now", "ten watts more", "ten watts less", "go back",
                        "add a hill rep", "add a VO2", "add a threshold", "add a sweet spot", "add a steady state", "add a thirty thirty", "give me a break", "thirty second breather", "one minute break", "trainer"]
    static let restSeconds = 60         // a break with no time given
    private static let numbers = ["a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "ten": 10,
                                  "fifteen": 15, "twenty": 20, "thirty": 30, "forty": 40, "forty-five": 45, "sixty": 60, "ninety": 90]

    static func parse(_ heard: String, needsWake: Bool) -> Command? {
        var text = heard.lowercased().replacingOccurrences(of: "₂", with: "2").replacingOccurrences(of: "[^a-z0-9 -]", with: " ", options: .regularExpression)
            .split(separator: " ").joined(separator: " ").replacingOccurrences(of: "forty five", with: "45")
        if needsWake {
            guard let r = text.range(of: wake, options: .backwards) else { return nil }
            text = String(text[r.upperBound...])
        }
        if match(text, "\\b(next step|next set|call it now)\\b") != nil { return .nextStep }
        if match(text, "\\bgo back\\b") != nil { return .goBack }
        for s in NamedSet.allCases where match(text, "\\b(?:add|another) (?:(?:a|an|another|one) )?(?:more )?\(s.phrase)s?\\b") != nil { return .add(s) }
        if let m = match(text, "\\b([a-z0-9-]+)[ -](minute|second)s? (?:break|breather)\\b"), let n = number(m[1]) {
            let s = m[2] == "minute" ? n * 60 : n
            return (5...600).contains(s) ? .rest(s) : nil
        }
        if match(text, "\\b(?:give me|gimme|take|need) a (?:quick |short |little )?(?:break|breather)\\b") != nil { return .rest(restSeconds) }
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
    struct Step: Equatable {
        var name: String, watts: Int, seconds: Double
        let work: Bool
        let planned: (watts: Int, seconds: Double)      // as first written, for going back to a finished step
        var block = false                               // part of a 30/30, which stays in one piece
        var leftAt: Double?                             // where the rider was when this step was ended early

        init(_ name: String, _ watts: Int, _ seconds: Double, work: Bool = false) {
            self.name = name; self.watts = watts; self.seconds = seconds; self.work = work; planned = (watts, seconds)
        }
        static func == (a: Step, b: Step) -> Bool { a.name == b.name && a.watts == b.watts && a.seconds == b.seconds }
    }
    static let late = 10.0     // "one more minute" this early in a step means the step that just ended

    let ftp: Int
    var steps: [Step]
    var index = 0, elapsed = 0.0
    /// A break sits on top of the current step, whose own clock holds until the break is over.
    private(set) var rest: Step?
    private var restElapsed = 0.0
    private var sinceRest: Double?      // time since a break ended in this step
    private var wentBack = false        // the rider chose to be in this step, so adding time means this one

    /// Power follows FTP. Steps are short on purpose: this is for trying commands, not training.
    init(ftp: Int = 230) {
        self.ftp = ftp
        let easy = Power.watts(Power.easy, of: ftp), set = Power.watts(Power.practiceSet, of: ftp), recovery = Power.watts(Power.recovery, of: ftp)
        steps = [Step("Warm-up", easy, 180), Step("Set 1", set, 180, work: true), Step("Recovery", recovery, 60),
                 Step("Set 2", set, 180, work: true), Step("Cool-down", easy, 180)]
    }
    /// This ride's recovery wattage, which is also what a break drops to.
    var recoveryWatts: Int { Power.watts(Power.recovery, of: ftp) }

    var step: Step { rest ?? steps[index] }
    var left: Double { max(0, rest.map { $0.seconds - restElapsed } ?? steps[index].seconds - elapsed) }
    var isLast: Bool { index == steps.count - 1 }

    /// Moves the clock on. Returns true when the step changed.
    mutating func tick(_ dt: Double) -> Bool {
        if let r = rest {
            restElapsed += dt
            guard restElapsed >= r.seconds else { return false }
            let over = restElapsed - r.seconds
            rest = nil; sinceRest = over; elapsed += over
            return true
        }
        elapsed += dt
        if let s = sinceRest { sinceRest = s + dt }
        if isLast { elapsed = min(elapsed, step.seconds) }
        guard elapsed >= step.seconds, !isLast else { return false }
        advance(finished: true)
        return true
    }

    private mutating func advance(finished: Bool) {
        steps[index].leftAt = finished ? nil : elapsed
        elapsed = finished ? elapsed - steps[index].seconds : 0
        index += 1
        wentBack = false; sinceRest = nil
    }

    private mutating func startRest(_ seconds: Int) {
        rest = Step("Break", min(recoveryWatts, steps[index].watts), Double(seconds))      // a break never gets harder
        restElapsed = 0; sinceRest = nil
    }

    /// `ago` is how long before now the rider started speaking, so the command lands on the step they meant.
    mutating func apply(_ c: Command, ago: Double = 0) -> String {
        switch c {
        case .addTime(let s):
            if rest != nil {
                rest?.seconds += Double(s)
                return "\(c.name) on \(step.name)"
            }
            if let since = sinceRest, since - ago < Ride.late {
                startRest(s)
                return "\(c.name), back to \(step.name)"
            }
            if index > 0, !wentBack, elapsed - ago < Ride.late {
                index -= 1
                steps[index].seconds += Double(s)
                steps[index].leftAt = nil
                elapsed = steps[index].seconds - Double(s)
                wentBack = true; sinceRest = nil
                return "\(c.name), back to \(step.name)"
            }
            steps[index].seconds += Double(s)
            return "\(c.name) on \(step.name)"
        case .nextStep:
            if rest != nil {
                rest = nil; sinceRest = 0
                return "Break over, back to \(step.name)"
            }
            guard !isLast else { return "Already on the last step" }
            advance(finished: false)
            return "Moved to \(step.name)"
        case .goBack:
            if rest != nil {
                rest = nil; wentBack = true
                return "Back to \(step.name), where you left off"
            }
            guard index > 0 else { return "Already on the first step" }
            index -= 1
            wentBack = true; sinceRest = nil
            if let spot = steps[index].leftAt {
                elapsed = spot; steps[index].leftAt = nil
                return "Back to \(step.name), where you left off"
            }
            elapsed = 0
            steps[index].watts = steps[index].planned.watts; steps[index].seconds = steps[index].planned.seconds
            return "Back to the start of \(step.name)"
        case .add(let s):
            return add(s)
        case .rest(let s):
            guard rest == nil else { return "Already on a break" }
            let from = step.name
            startRest(s)
            return "\(c.name), then back to \(from)"
        case .watts(let w):
            let new = Safety.clamp(step.watts + w)
            if rest != nil { rest?.watts = new } else { steps[index].watts = new }
            return "\(step.name) is now \(step.watts) W"
        }
    }

    /// Goes in after the current step, or after the recovery that follows it, with recovery between hard steps.
    private mutating func add(_ set: NamedSet) -> String {
        let recovery = Step("Recovery", recoveryWatts, set == .thirties ? 300 : set.off)
        var new: [Step] = []
        for n in 1...set.reps {
            var on = Step(set.reps > 1 ? "\(set.rawValue) \(n) of \(set.reps)" : set.rawValue, set.watts(ftp: ftp), set.on, work: true)
            on.block = set.reps > 1
            new.append(on)
            if set.reps > 1 { var off = Step("Easy", recoveryWatts, set.off); off.block = true; new.append(off) }
        }
        if isLast {      // nothing comes after the cool-down, so the set starts now and the cool-down finishes afterwards
            steps[index].seconds -= elapsed
            steps.insert(contentsOf: new + [recovery], at: index)
            elapsed = 0; rest = nil; sinceRest = nil; wentBack = true
            return "\(set.rawValue) starts now"
        }
        var at = index + 1
        if steps[index].block { while steps[at].block { at += 1 } }      // never split a 30/30
        func hard(_ s: Step) -> Bool { s.work || s.block }
        if hard(steps[at - 1]), !hard(steps[at]), at < steps.count - 1 { at += 1 }
        let before = steps[at - 1]
        if hard(before) { new.insert(recovery, at: 0) }
        if hard(steps[at]) { new.append(recovery) }
        steps.insert(contentsOf: new, at: at)
        return "\(set.rawValue) added after \(before.name)"
    }
}
