import XCTest
@testable import Kaltoe

final class ClockInRulesTests: XCTestCase {
    private let cal = TestCalendar.seoul
    private let nine = TimeOfDay(9, 0)
    private func d(_ h: Int, _ m: Int, _ s: Int = 0, day: Int = 23) -> Date { TestCalendar.date(h, m, s, day: day) }

    // MARK: 규칙 2 — 첫 사용 시각

    func testFirstUse_setWhenUnlocked_keptAfterLock() {
        let f = ClockInRules.firstUse(current: nil, activation: d(8, 50), isLocked: false, now: d(8, 50), calendar: cal)
        XCTAssertEqual(f, d(8, 50))
        // 8:55 잠그고 9:20 다시 풀어도 첫 사용 시각은 8:50 그대로
        XCTAssertEqual(ClockInRules.firstUse(current: f, activation: d(9, 20), isLocked: false, now: d(9, 20), calendar: cal), d(8, 50))
    }

    func testFirstUse_notSetWhileLocked() {
        XCTAssertNil(ClockInRules.firstUse(current: nil, activation: d(9, 5), isLocked: true, now: d(9, 5), calendar: cal))
    }

    func testFirstUse_yesterdayIsDropped_activationClampedToMidnightAndNow() {
        let yesterday = d(23, 0, day: 22)
        XCTAssertEqual(ClockInRules.firstUse(current: yesterday, activation: yesterday, isLocked: false, now: d(0, 30), calendar: cal),
                       d(0, 0), "밤새 쓰던 중이면 오늘 0시")
        XCTAssertNil(ClockInRules.firstUse(current: yesterday, activation: yesterday, isLocked: true, now: d(7, 0), calendar: cal))
        XCTAssertEqual(ClockInRules.firstUse(current: nil, activation: d(9, 30), isLocked: false, now: d(9, 5), calendar: cal), d(9, 5))
    }

    // MARK: 규칙 2·3 — 기록 시각

    func testRule2_firstUseAfterNine_clocksInThen() {
        XCTAssertEqual(ClockInRules.decide(now: d(9, 16), firstUse: d(9, 16), earliestStart: nine, calendar: cal), d(9, 16))
    }

    func testRule2_firstUseBeforeNine_clocksInAtNine() {
        XCTAssertEqual(ClockInRules.decide(now: d(9, 0), firstUse: d(8, 40), earliestStart: nine, calendar: cal), d(9, 0))
        // 8:50 풀고 잠근 뒤 9:20 다시 풀어도 09:00
        XCTAssertEqual(ClockInRules.decide(now: d(9, 20), firstUse: d(8, 50), earliestStart: nine, calendar: cal), d(9, 0))
    }

    func testRule2_noFirstUse_noRecord() {
        XCTAssertNil(ClockInRules.decide(now: d(9, 30), firstUse: nil, earliestStart: nine, calendar: cal))
        XCTAssertNil(ClockInRules.decide(now: d(9, 30), firstUse: d(8, 0, day: 22), earliestStart: nine, calendar: cal), "어제 것은 무시")
    }

    func testRule2_firstUseInFutureIsClampedToNow() {
        XCTAssertEqual(ClockInRules.decide(now: d(9, 5), firstUse: d(9, 30), earliestStart: nine, calendar: cal), d(9, 5))
    }

    func testRule2_customEarliestStart() {
        let eight = TimeOfDay(8, 0)
        XCTAssertEqual(ClockInRules.decide(now: d(8, 30), firstUse: d(8, 30), earliestStart: eight, calendar: cal), d(8, 30))
        XCTAssertEqual(ClockInRules.decide(now: d(8, 0), firstUse: d(7, 50), earliestStart: eight, calendar: cal), d(8, 0))
        XCTAssertNil(ClockInRules.decide(now: d(7, 59, 59), firstUse: d(7, 50), earliestStart: eight, calendar: cal))
        let late = TimeOfDay(10, 30)
        XCTAssertNil(ClockInRules.decide(now: d(10, 29), firstUse: d(9, 0), earliestStart: late, calendar: cal))
        XCTAssertEqual(ClockInRules.decide(now: d(11, 0), firstUse: d(11, 0), earliestStart: late, calendar: cal), d(11, 0))
    }

    func testRule3_beforeNine_noRecord() {
        XCTAssertNil(ClockInRules.decide(now: d(8, 59, 59), firstUse: d(8, 40), earliestStart: nine, calendar: cal))
        XCTAssertNil(ClockInRules.decide(now: d(0, 0, 0), firstUse: d(0, 0), earliestStart: nine, calendar: cal))
    }

    func testRule3_exactlyNine_isAllowed() {
        XCTAssertEqual(ClockInRules.decide(now: d(9, 0), firstUse: d(8, 0), earliestStart: nine, calendar: cal), d(9, 0))
    }
    // MARK: 규칙 5

    func testRule5_yesterdayRecordIsIgnoredAfterMidnight() {
        let yesterday = d(9, 16, day: 22)
        XCTAssertNil(ClockInRules.validRecord(yesterday, now: d(0, 0, 1), calendar: cal))
        XCTAssertNil(ClockInRules.validRecord(yesterday, now: d(23, 59, 59, day: 22).addingTimeInterval(1), calendar: cal))
        XCTAssertEqual(ClockInRules.validRecord(yesterday, now: d(23, 59, 59, day: 22), calendar: cal), yesterday)
        XCTAssertNil(ClockInRules.validRecord(nil, now: d(10, 0), calendar: cal))
    }

    func testRule5_midnightResetsToWaitingSnapshot() {
        let record = ClockInRules.validRecord(d(9, 16, day: 22), now: d(0, 0, 1), calendar: cal)
        XCTAssertEqual(SnapshotCalculator.make(now: d(0, 0, 1), clockIn: record, clockOut: nil).phase, .waiting)
    }

    func testDayKey_usesCalendarTimeZone() {
        XCTAssertEqual(ClockInRules.dayKey(d(0, 0, 1), calendar: cal), "2026-11-23")
        XCTAssertEqual(ClockInRules.dayKey(d(23, 59, 59), calendar: cal), "2026-11-23")
        // 같은 순간이라도 UTC 달력이면 전날 (15:00Z = 24:00 KST 직전)
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertEqual(ClockInRules.dayKey(d(0, 30), calendar: utc), "2026-11-22")
    }

    // MARK: 규칙 1 (보관)

    func testPurge_removesOnlyRecordsOlderThan14Days() {
        let now = d(10, 0)
        let keys = ["clockIn.2026-11-23", "clockIn.2026-11-09", "clockIn.2026-11-08",
                    "clockIn.2026-10-01", "clockIn.garbage", "other.2026-01-01"]
        XCTAssertEqual(Set(ClockInRules.keysToPurge(keys, now: now, calendar: cal)),
                       ["clockIn.2026-11-08", "clockIn.2026-10-01"])
    }

    func testStorage_oneRecordPerDay_persistsAndPurges() {
        let suite = "kaltoe.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = ClockInStorage(defaults: defaults, calendar: cal)

        XCTAssertTrue(storage.saveIfAbsent(d(9, 16)))
        XCTAssertFalse(storage.saveIfAbsent(d(10, 30)), "하루에 하나 — 두 번째는 무시")
        XCTAssertEqual(storage.load(for: d(18, 0)), d(9, 16))
        XCTAssertNil(storage.load(for: d(9, 0, day: 24)))
        XCTAssertEqual(defaults.object(forKey: "clockIn.2026-11-23") as? Double, d(9, 16).timeIntervalSince1970)

        XCTAssertTrue(storage.saveIfAbsent(d(9, 0, day: 1)))
        storage.purge(now: d(10, 0))
        XCTAssertNil(storage.load(for: d(9, 0, day: 1)))
        XCTAssertNotNil(storage.load(for: d(9, 0)))
    }
}
