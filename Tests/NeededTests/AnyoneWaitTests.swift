import XCTest
@testable import Needed

/// The hour of signals to anyone (AnyoneWait.swift): what the server's words
/// do to it, in whatever order they come. Foundation only: README, "Build",
/// says how to run it on Linux.
final class AnyoneWaitTests: XCTestCase {
    private let suite = "me.lovearound.anyone-wait-tests"
    private var defaults: UserDefaults!
    /// Since the process began, and on the wall: only the second one jumps.
    private var now: TimeInterval = 1000
    private var wall = Date(timeIntervalSince1970: 1_790_000_000)
    private var wait: AnyoneWait!

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        wait = process()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    private func process() -> AnyoneWait {
        AnyoneWait(defaults: defaults, clock: { self.now }, wall: { self.wall })
    }

    private func pass(_ seconds: TimeInterval) {
        now += seconds
        wall += seconds
    }

    // MARK: The message

    func testOnlyWholeSecondsWithinTheHourAreRead() {
        func read(_ value: String) -> Int? { AnyoneWait.seconds(in: "{\"type\":\"limits\",\"anyone_in\":\(value)}") }
        XCTAssertEqual(read("3540"), 3540)
        XCTAssertEqual(read("0"), 0)
        XCTAssertEqual(read("3600"), 3600)
        for bad in ["\"0\"", "null", "true", "false", "0.5", "-1", "3601", "99999999999", "1e99", "{}", "[0]", ""] {
            XCTAssertNil(read(bad), bad)
        }
        XCTAssertNil(AnyoneWait.seconds(in: "{\"type\":\"limits\"}"))
    }

    // MARK: The socket's word alone

    func testTheServersSecondsReplaceWhatWasKnown() {
        wait.told(3540, openedAt: now)
        XCTAssertEqual(wait.minutes(), 59)
        wait.told(61, openedAt: now)
        XCTAssertEqual(wait.minutes(), 2)
        wait.told(0, openedAt: now)
        XCTAssertNil(wait.minutes())
    }

    func testItCountsDownToNothing() {
        wait.told(120, openedAt: now)
        pass(60)
        XCTAssertEqual(wait.minutes(), 1)
        pass(60)
        XCTAssertNil(wait.minutes())
    }

    func testAClockSetForwardOrBackChangesNothingWhileTheProcessLives() {
        wait.told(1800, openedAt: now)
        wall += 5 * 3600
        XCTAssertEqual(wait.minutes(), 30)
        wall -= 30 * 3600
        XCTAssertEqual(wait.minutes(), 30)
    }

    // MARK: The next process

    func testANewProcessGoesOnFromTheSavedTime() {
        wait.told(1800, openedAt: now)
        pass(600)
        now = 5
        XCTAssertEqual(process().minutes(), 20)
        wait.told(0, openedAt: now)
        XCTAssertNil(process().minutes())
    }

    func testASavedTimeFromTheFutureIsAnHourAtMost() {
        wait.told(1800, openedAt: now)
        wall -= 30 * 3600
        XCTAssertEqual(process().minutes(), 60)
    }

    func testTheTimeAnOlderVersionSavedCounts() {
        defaults.set(wall.addingTimeInterval(-50 * 60), forKey: "anyoneSentAt")
        XCTAssertEqual(process().minutes(), 10)
    }

    // MARK: The answers, and `limits` around them

    func testAcceptedIsAWholeHourAndFlewFromHere() {
        wait.accepted(startedAt: now)
        XCTAssertEqual(wait.until, now + 3600)
        pass(119)
        XCTAssertTrue(wait.justSent())
        pass(1)
        XCTAssertFalse(wait.justSent())
    }

    func testASignalFromElsewhereDidNotFlyFromHere() {
        wait.told(3600, openedAt: now)
        XCTAssertEqual(wait.minutes(), 60)
        XCTAssertFalse(wait.justSent())
        wait.refused(3600)
        XCTAssertFalse(wait.justSent())
        wait.refused(nil)
        XCTAssertFalse(wait.justSent())
    }

    /// The answer may take its time; the hour began when the server said so.
    func testALateAnswerDoesNotBeginTheHourAgain() {
        let started = now
        pass(1)
        wait.told(3600, openedAt: started - 5)
        let until = wait.until
        pass(30)
        wait.accepted(startedAt: started)
        XCTAssertEqual(wait.until, until)
    }

    func testAnOldZeroDuringTheSendGivesWayToTheAnswer() {
        let started = now
        wait.told(0, openedAt: started - 1)
        wait.accepted(startedAt: started)
        XCTAssertEqual(wait.minutes(), 60)
    }

    /// A socket opened before the answer may still bring what was true before it.
    func testAnOldZeroAfterTheAnswerIsNotTaken() {
        let opened = now
        pass(1)
        wait.accepted(startedAt: now)
        pass(1)
        wait.told(0, openedAt: opened)
        XCTAssertEqual(wait.minutes(), 60)
    }

    func testASocketOpenedAfterTheAnswerIsBelieved() {
        wait.accepted(startedAt: now)
        pass(60)
        wait.told(0, openedAt: now)
        XCTAssertNil(wait.minutes())
    }

    func testRefusedWaitsExactlyWhatTheServerSays() {
        wait.refused(25 * 60)
        XCTAssertEqual(wait.minutes(), 25)
        wait.told(0, openedAt: now - 1)
        XCTAssertEqual(wait.minutes(), 25)
    }

    func testRefusedWithinTheHourOnly() {
        wait.refused(9000)
        XCTAssertEqual(wait.minutes(), 60)
        wait.clear()
        wait.refused(-5)
        XCTAssertNil(wait.minutes())
    }

    /// No time in the refusal: an hour, unless the server has said more exactly, before or after.
    func testRefusedWithoutATime() {
        wait.refused(nil)
        XCTAssertEqual(wait.minutes(), 60)
        wait.told(1200, openedAt: now - 1)
        XCTAssertEqual(wait.minutes(), 20)
        wait.refused(nil)
        XCTAssertEqual(wait.minutes(), 20)
    }

    /// Another device's signal took the next hour while the refusal was on its way.
    func testALateRefusalDoesNotShortenANewerHour() {
        wait.told(3600, openedAt: now - 5)
        wait.refused(1)
        XCTAssertEqual(wait.minutes(), 60)
    }

    /// Signed out: nothing of the last account's is left, not even for a socket opened before.
    func testClearForgetsTheAnswerToo() {
        wait.accepted(startedAt: now)
        wait.clear()
        XCTAssertNil(wait.minutes())
        XCTAssertFalse(wait.justSent())
        XCTAssertNil(process().minutes())
        wait.told(600, openedAt: now - 1)
        XCTAssertEqual(wait.minutes(), 10)
    }

    /// The clock the app counts by only goes forward.
    func testTheClockGoesForward() {
        let before = AnyoneWait.now()
        Thread.sleep(forTimeInterval: 0.02)
        XCTAssertGreaterThan(AnyoneWait.now(), before + 0.015)
    }
}
