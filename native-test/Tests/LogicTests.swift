import XCTest
@testable import TrainerTest

final class LogicTests: XCTestCase {
    func testLimits() {
        XCTAssertEqual(Safety.clamp(900), 320)
        XCTAssertEqual(Safety.clamp(-5), 50)
        XCTAssertEqual(Safety.clamp(190, trainerMax: 150), 150)
    }
    func testClimbs() {
        XCTAssertEqual(Safety.next(from: nil, to: 120, cadence: nil), 50)
        XCTAssertEqual(Safety.next(from: 50, to: 120, cadence: 85), 60)
        XCTAssertNil(Safety.next(from: 50, to: 120, cadence: 20))
        XCTAssertNil(Safety.next(from: 50, to: 120, cadence: nil))
        XCTAssertEqual(Safety.next(from: 120, to: 80, cadence: nil), 80)
        XCTAssertNil(Safety.next(from: 80, to: 80, cadence: 85))
    }
    func testBytes() {
        XCTAssertEqual(FTMS.setPower(150), Data([0x05, 0x96, 0x00]))
        XCTAssertEqual(FTMS.setPower(200), Data([0x05, 0xC8, 0x00]))
        // speed, cadence 90 rpm, power 150 W
        let bike = FTMS.bike(Data([0x44, 0x00, 0xE8, 0x03, 0xB4, 0x00, 0x96, 0x00]))
        XCTAssertEqual(bike.cadence, 90)
        XCTAssertEqual(bike.power, 150)
        XCTAssertNil(FTMS.bike(Data([0x44])).power)
        // a slice of a larger message must read the same
        XCTAssertEqual(FTMS.int16(Data([9, 9, 0x96, 0x00]).dropFirst(2), 0), 150)
    }
    func testPhrases() {
        let cases: [(String, Command?)] = [
            ("One more minute.", .addTime(60)), ("1 more minute", .addTime(60)), ("30 more seconds", .addTime(30)), ("thirty more seconds", .addTime(30)),
            ("give me five more minutes", .addTime(300)), ("another minute", .addTime(60)), ("another 30 seconds", .addTime(30)),
            ("next step", .nextStep), ("okay next set", .nextStep), ("call it now", .nextStep),
            ("10 watts more", .watts(10)), ("ten watts less", .watts(-10)), ("10 more", nil), ("ten more minutes", .addTime(600)), ("forty five more seconds", .addTime(45)),
            ("one more", nil), ("some more minutes", nil), ("stop", nil), ("40 more minutes", nil), ("", nil),
            ("10 more seconds", .addTime(10)), ("Go back.", .goBack), ("Add a Hill rep", .add(.hillRep)), ("add another hill rep", .add(.hillRep)), ("the hill", nil),
            ("Add a VO2.", .add(.vo2)), ("add a VO₂ max", .add(.vo2)), ("add a v o two", .add(.vo2)), ("Add a threshold", .add(.threshold)), ("another sweet spot", .add(.sweetSpot)),
            ("add a steady state", .add(.steadyState)), ("add a 30/30", .add(.thirties)), ("Add a 30-30", .add(.thirties)), ("add a thirty thirty", .add(.thirties)), ("add a 3030", .add(.thirties)), ("add one more minute", .addTime(60)), ("threshold", nil),
            ("Give me a break.", .rest(60)), ("30 second breather", .rest(30)), ("give me a 30-second break", .rest(30)), ("two minute break", .rest(120)),
            ("forty-five second break", .rest(45)), ("90 minute break", nil), ("commercial break", nil), ("one more minute break", .addTime(60))]
        for (text, want) in cases { XCTAssertEqual(Parser.parse(text, needsWake: false), want, text) }
    }
    func testWakeWord() {
        XCTAssertNil(Parser.parse("one more minute", needsWake: true))
        XCTAssertEqual(Parser.parse("Trainer, one more minute", needsWake: true), .addTime(60))
        XCTAssertNil(Parser.parse("next step trainer", needsWake: true))
    }
    func testAddTimeGoesToTheStepTheRiderMeant() {
        var r = Ride(); r.index = 1; r.elapsed = 4
        _ = r.apply(.addTime(60))
        XCTAssertEqual(r.index, 0); XCTAssertEqual(r.left, 60)
        r = Ride(); r.index = 1; r.elapsed = 30
        _ = r.apply(.addTime(60))
        XCTAssertEqual(r.index, 1); XCTAssertEqual(r.left, 210)
        // began speaking at 9 s, understood at 11 s
        r = Ride(); r.index = 1; r.elapsed = 11
        _ = r.apply(.addTime(60), ago: 2)
        XCTAssertEqual(r.index, 0)
    }
    func testStepsAdvance() {
        var r = Ride(); r.elapsed = 179.5
        XCTAssertTrue(r.tick(1)); XCTAssertEqual(r.index, 1); XCTAssertEqual(r.elapsed, 0.5)
        _ = r.apply(.nextStep); XCTAssertEqual(r.index, 2); XCTAssertEqual(r.elapsed, 0)
        r.index = 4; XCTAssertEqual(r.apply(.nextStep), "Already on the last step")
        r = Ride(); r.index = 1; r.steps[1].watts = 315; _ = r.apply(.watts(10)); XCTAssertEqual(r.step.watts, 320)
    }
    func testGoBack() {
        // ended early: same spot, with changes kept
        var r = Ride(); r.index = 1; r.elapsed = 100
        _ = r.apply(.watts(10)); _ = r.apply(.nextStep); _ = r.tick(20)
        _ = r.apply(.goBack)
        XCTAssertEqual(r.index, 1); XCTAssertEqual(r.elapsed, 100); XCTAssertEqual(r.step.watts, 185)
        // finished: from the start, as planned
        r = Ride(); r.index = 1; r.elapsed = 100
        _ = r.apply(.watts(10)); _ = r.apply(.addTime(60))
        XCTAssertTrue(r.tick(141)); _ = r.apply(.goBack)
        XCTAssertEqual(r.index, 1); XCTAssertEqual(r.left, 180); XCTAssertEqual(r.step.watts, 175)
        // adding time right after going back extends the step you went back to
        _ = r.apply(.addTime(60)); XCTAssertEqual(r.index, 1); XCTAssertEqual(r.left, 240)
        r = Ride(); XCTAssertEqual(r.apply(.goBack), "Already on the first step")
    }
    func testBreak() {
        var r = Ride(); r.index = 1; r.elapsed = 50
        _ = r.apply(.rest(30))
        XCTAssertEqual(r.step.name, "Break"); XCTAssertEqual(r.step.watts, 150); XCTAssertEqual(r.left, 30)
        XCTAssertEqual(r.apply(.rest(60)), "Already on a break")
        _ = r.apply(.addTime(30)); XCTAssertEqual(r.left, 60)
        XCTAssertFalse(r.tick(59)); XCTAssertTrue(r.tick(1))
        XCTAssertEqual(r.step.name, "Set 1"); XCTAssertEqual(r.step.watts, 175); XCTAssertEqual(r.left, 130)
        // within 10 seconds of a break ending, adding time means the break
        _ = r.tick(5); _ = r.apply(.addTime(60))
        XCTAssertEqual(r.step.name, "Break"); XCTAssertEqual(r.left, 60)
        // next step ends only the break
        _ = r.apply(.nextStep); XCTAssertEqual(r.step.name, "Set 1"); XCTAssertEqual(r.left, 125)
        _ = r.tick(11); _ = r.apply(.addTime(60)); XCTAssertEqual(r.step.name, "Set 1"); XCTAssertEqual(r.left, 174)
        // a break never raises the watts
        r = Ride(); r.steps[0].watts = 60; _ = r.apply(.rest(30)); XCTAssertEqual(r.step.watts, 60)
    }
    func testPowerFollowsFTP() {
        XCTAssertEqual(Ride(ftp: 230).steps.map(\.watts), [160, 175, 150, 175, 160])
        XCTAssertEqual(Ride(ftp: 250).steps.map(\.watts), [175, 190, 165, 190, 175])
        XCTAssertEqual(NamedSet.allCases.map { $0.watts(ftp: 230) }, [210, 235, 225, 230, 265, 300])
        XCTAssertEqual(NamedSet.thirties.watts(ftp: 300), Safety.ceiling)
    }
    func testAddSet() {
        func names(_ s: NamedSet, from i: Int) -> [String] {
            var r = Ride(); r.index = i; r.elapsed = 20; _ = r.apply(.add(s)); return r.steps.map(\.name)
        }
        XCTAssertEqual(names(.hillRep, from: 0), ["Warm-up", "Hill Rep", "Recovery", "Set 1", "Recovery", "Set 2", "Cool-down"])
        XCTAssertEqual(names(.vo2, from: 1), ["Warm-up", "Set 1", "Recovery", "VO2 Max", "Recovery", "Set 2", "Cool-down"])
        XCTAssertEqual(names(.hillRep, from: 2), names(.hillRep, from: 1))
        XCTAssertEqual(names(.threshold, from: 3), ["Warm-up", "Set 1", "Recovery", "Set 2", "Recovery", "Threshold", "Cool-down"])
        var r = Ride(); r.index = 4; r.elapsed = 100
        _ = r.apply(.add(.hillRep)); XCTAssertEqual(r.step.name, "Hill Rep"); XCTAssertEqual(r.step.watts, 235); XCTAssertEqual(r.left, 600)
        _ = r.tick(600); XCTAssertEqual(r.step.watts, 150); XCTAssertEqual(r.left, 300)
        _ = r.tick(300); XCTAssertEqual(r.step.name, "Cool-down"); XCTAssertEqual(r.left, 80)
    }
    func testThirties() {
        var r = Ride(); _ = r.apply(.add(.thirties))
        XCTAssertEqual(r.steps.count, 5 + 20 + 1)       // ten on, ten easy, then recovery before Set 1
        XCTAssertEqual(r.steps[1].name, "30/30 1 of 10"); XCTAssertEqual(r.steps[1].watts, 300); XCTAssertEqual(r.steps[1].seconds, 30)
        XCTAssertEqual(r.steps[20].watts, 150); XCTAssertEqual(r.steps[20].seconds, 30)
        XCTAssertEqual(r.steps[21].name, "Recovery"); XCTAssertEqual(r.steps[21].seconds, 300)
        // a set added partway through waits for the whole 30/30 and its recovery
        r.index = 5; _ = r.apply(.add(.hillRep))
        XCTAssertEqual(r.steps[21...24].map(\.name), ["Recovery", "Hill Rep", "Recovery", "Set 1"])
        // straight before the cool-down
        r = Ride(); r.index = 3; _ = r.apply(.add(.thirties))
        XCTAssertEqual(r.steps[4].name, "Recovery"); XCTAssertEqual(r.steps.count, 5 + 1 + 20); XCTAssertEqual(r.steps.last?.name, "Cool-down")
    }
}
