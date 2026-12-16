import XCTest
@testable import TrainerTest

final class LogicTests: XCTestCase {
    func testLimits() {
        XCTAssertEqual(Safety.clamp(900), 200)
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
            ("one more", nil), ("some more minutes", nil), ("stop", nil), ("40 more minutes", nil), ("", nil)]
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
        r = Ride(); r.index = 1; r.steps[1].watts = 195; _ = r.apply(.watts(10)); XCTAssertEqual(r.step.watts, 200)
    }
}
