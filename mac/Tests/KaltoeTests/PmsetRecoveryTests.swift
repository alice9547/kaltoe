import XCTest
@testable import Kaltoe

/// 이 맥의 실제 `pmset -g log` 줄(2026-11-23)을 줄여서 쓴다. 카테고리 뒤 공백은 탭 섞인 실제 형식 그대로.
final class PmsetRecoveryTests: XCTestCase {
    private let cal = TestCalendar.seoul
    private var nine: Date { TestCalendar.date(9, 0) }

    private let real = """
    2026-11-23 05:45:34 +0900 DarkWake            \tDarkWake from Deep Idle [CDNPB] : due to NUB.SPMI0Sw3IRQ nub-spmi0.0x02 rtc/Maintenance Using AC (Charge:80%)           
    2026-11-23 05:45:34 +0900 WakeDetails         \tDriverReason:NUB.SPMI0Sw3IRQ - DriverDetails:                              
    2026-11-23 05:45:34 +0900 WakeTime            \tWakeTime: 0.157 sec                                                        \t
    2026-11-23 08:02:28 +0900 Wake Requests       \t[process=dasd request=SleepService deltaSecs=1055 wakeAt=2026-11-23 08:20:03 info="x"]
    2026-11-23 08:18:49 +0900 DarkWake            \tDarkWake from Deep Idle [CDNPB] : due to NUB.SPMI0Sw3IRQ nub-spmi0.0x02 rtc/Maintenance Using AC (Charge:80%)           
    2026-11-23 08:55:00 +0900 Wake                \tDarkWake to FullWake from Deep Idle [CDNVA] : due to HID Activity Using AC (Charge:80%)           
    2026-11-23 09:16:46 +0900 Wake                \tDarkWake to FullWake from Deep Idle [CDNVA] : due to HID Activity Using AC (Charge:80%)           
    2026-11-23 09:16:46 +0900 WakeDetails         \tDriverReason:NUB.SPMI0Sw3IRQ - DriverDetails:                              
    2026-11-23 10:04:49 +0900 DarkWake            \tDarkWake from Deep Idle [CDNP] : due to smc.sysState.Wake(0x70070000) wifibt SMC.OutboxNotEmpty/ Using AC (Charge:80%) 25 secs
    2026-11-23 10:05:14 +0900 Wake                \tDarkWake to FullWake from Deep Idle [CDNVA] : due to UserActivity Assertion Using AC (Charge:80%)           
    2026-11-23 12:38:36 +0900 Wake                \tWake from Deep Idle [CDNVA] : due to smc.sysState.Wake(0x70070000) wifibt SMC.OutboxNotEmpty bluetooth-pcie/HID Activity Using AC (Charge:80%) 80 secs   
    2026-11-23 13:27:17 +0900 Wake                \tDarkWake to FullWake from Deep Idle [CDNVA] : due to HID Activity Using AC (Charge:80%)           
    Sleep/Wakes since boot:1166   Dark Wake Count in this sleep cycle:1
    """

    func testParser_adoptsFullWakeOnly() {
        let times = PmsetLogParser.fullWakeTimes(in: real)
        XCTAssertEqual(times, [
            TestCalendar.date(8, 55), TestCalendar.date(9, 16, 46), TestCalendar.date(10, 5, 14),
            TestCalendar.date(12, 38, 36), TestCalendar.date(13, 27, 17),
        ])
    }

    func testParser_excludesDarkWakeWakeRequestsAndDetails() {
        let log = """
        2026-11-23 09:10:00 +0900 DarkWake            \tDarkWake from Deep Idle [CDNP] : due to something
        2026-11-23 09:10:00 +0900 Wake Requests       \t[process=powerd request=UserWake]
        2026-11-23 09:10:00 +0900 WakeDetails         \tDriverReason:x
        2026-11-23 09:10:00 +0900 WakeTime            \tWakeTime: 0.1 sec
        2026-11-23 09:10:00 +0900 Kernel Client Acks  \tDelays to Wake notifications: [x]
        """
        XCTAssertEqual(PmsetLogParser.fullWakeTimes(in: log), [])
    }

    func testParser_handlesSpaceSeparatorAndOtherOffsets() {
        let log = "2026-11-23 09:30:00 +0900 Wake \tFullWake from Normal Sleep\n2026-11-23 00:30:00 +0000 Wake    DarkWake to FullWake from Deep Idle [CDNVA]"
        let times = PmsetLogParser.fullWakeTimes(in: log)
        XCTAssertEqual(times.count, 2)
        XCTAssertEqual(times[0], TestCalendar.date(9, 30))
        XCTAssertEqual(times[1], TestCalendar.date(9, 30), "+0000 의 00:30 은 서울 09:30")
    }

    // 복구 시각 결정

    func testRecovery_fullWakeBeforeNine_clampsToNine() {
        // 8:55 에 깨워 계속 썼으면 9시 이후 다음 깨어남(09:16:46)이 아니라 9시 출근
        let t = PmsetRecovery.clockIn(fromLog: real, boot: nil, nineAM: nine, now: TestCalendar.date(15, 0), calendar: cal)
        XCTAssertEqual(t, nine)
    }

    func testRecovery_picksFirstFullWakeAfterNine_whenNoneBefore() {
        let log = """
        2026-11-23 10:05:14 +0900 Wake                \tDarkWake to FullWake from Deep Idle [CDNVA] : due to UserActivity Assertion
        2026-11-23 09:16:46 +0900 Wake                \tDarkWake to FullWake from Deep Idle [CDNVA] : due to HID Activity
        """
        let t = PmsetRecovery.clockIn(fromLog: log, boot: nil, nineAM: nine, now: TestCalendar.date(15, 0), calendar: cal)
        XCTAssertEqual(t, TestCalendar.date(9, 16, 46))
    }

    func testRecovery_ignoresYesterdaysWakeAndBoot() {
        let log = "2026-11-22 23:50:00 +0900 Wake \tDarkWake to FullWake from Deep Idle [CDNVA] : due to HID Activity\n"
            + "2026-11-23 10:20:00 +0900 Wake \tDarkWake to FullWake from Deep Idle [CDNVA] : due to HID Activity"
        let yesterdayBoot = TestCalendar.date(9, 0).addingTimeInterval(-86_400)
        XCTAssertEqual(PmsetRecovery.clockIn(fromLog: log, boot: yesterdayBoot, nineAM: nine, now: TestCalendar.date(11, 0), calendar: cal),
                       TestCalendar.date(10, 20))
    }

    func testRecovery_ignoresFullWakesAfterNow() {
        let t = PmsetRecovery.clockIn(fromLog: real, boot: nil, nineAM: nine, now: TestCalendar.date(9, 10), calendar: cal)
        XCTAssertEqual(t, nine, "9:10 시점의 후보는 8:55 뿐 → 9시")
    }

    func testRecovery_darkWakeOnlyIsNotCandidate_noCandidateMeansNine() {
        let log = """
        2026-11-23 09:20:00 +0900 DarkWake            \tDarkWake from Deep Idle [CDNP] : due to x
        2026-11-23 09:40:00 +0900 DarkWake            \tDarkWake from Deep Idle [CDNP] : due to y
        """
        XCTAssertEqual(PmsetRecovery.clockIn(fromLog: log, boot: nil, nineAM: nine, now: TestCalendar.date(11, 0), calendar: cal), nine)
    }

    func testRecovery_emptyLogMeansNine() {
        XCTAssertEqual(PmsetRecovery.clockIn(fromLog: "", boot: nil, nineAM: nine, now: TestCalendar.date(11, 0), calendar: cal), nine)
    }

    func testRecovery_bootAfterNineIsCandidate_earliestWins() {
        let now = TestCalendar.date(15, 0)
        let log = "2026-11-23 09:16:46 +0900 Wake \tDarkWake to FullWake from Deep Idle [CDNVA] : due to HID Activity"
        // 부팅 09:05 < 첫 FullWake 09:16:46 → 부팅 채택
        XCTAssertEqual(PmsetRecovery.clockIn(fromLog: log, boot: TestCalendar.date(9, 5), nineAM: nine, now: now, calendar: cal),
                       TestCalendar.date(9, 5))
        // 부팅 09:30 > 09:16:46 → FullWake 채택
        XCTAssertEqual(PmsetRecovery.clockIn(fromLog: log, boot: TestCalendar.date(9, 30), nineAM: nine, now: now, calendar: cal),
                       TestCalendar.date(9, 16, 46))
    }

    func testRecovery_bootBeforeNineClampsToNine() {
        let log = "2026-11-23 09:40:00 +0900 Wake \tDarkWake to FullWake from Deep Idle [CDNVA] : due to HID Activity"
        XCTAssertEqual(PmsetRecovery.clockIn(fromLog: log, boot: TestCalendar.date(7, 0), nineAM: nine, now: TestCalendar.date(11, 0), calendar: cal),
                       nine, "7시에 켜서 계속 썼으면 9시 출근")
    }

    // 잠금 해제 로그 (1순위)

    private func unlockLine(_ hms: String, day: String = "2026-11-23") -> String {
        "\(day) \(hms).715 Df loginwindow[410:1204] [com.apple.loginwindow.logging:Standard] -[LWScreenLock sendScreenUnlockedNotification] |      sendNotificationOf kScreenIsUnlocked"
    }

    func testUnlockParser_readsLocalTimes_ignoresOtherLines() {
        let log = """
        Timestamp               Ty Process[PID:TID]
        \(unlockLine("08:12:30"))
        \(unlockLine("08:12:30"))
        2026-11-23 08:12:30.700 Df loginwindow[410:1204] [com.apple.loginwindow.logging:Standard] -[LWScreenLock setScreenIsLocked:]_block_invoke | enter, setting to 0
        \(unlockLine("11:05:00"))
        """
        let times = UnlockLogParser.unlockTimes(in: log, timeZone: cal.timeZone)
        XCTAssertEqual(times.count, 3)
        XCTAssertEqual(times.min()!.timeIntervalSince(TestCalendar.date(8, 12, 30)), 0.715, accuracy: 0.001)
    }

    func testRecovery_unlockLogWins_overLaterWake() {
        // 밤새 안 잠들어 8시대 깨어남 기록은 없고 11:05 깨어남만 있는 맥 — 실제 잠금 해제 8:12 → 09:00
        let unlocks = [unlockLine("08:12:30"), unlockLine("11:05:00")].joined(separator: "\n")
        let wake = "2026-11-23 11:05:00 +0900 Wake \tDarkWake to FullWake from Deep Idle [CDNVA] : due to HID Activity"
        XCTAssertEqual(PmsetRecovery.clockIn(unlockLog: unlocks, fromLog: wake, boot: nil, nineAM: nine,
                                             now: TestCalendar.date(15, 0), calendar: cal), nine)
    }

    func testRecovery_unlockAfterNine_isClockIn_evenIfEarlierWakeWithoutUnlock() {
        // 6시 깨어남(아무도 안 풂) 은 무시되고 첫 잠금 해제 10:00
        let wake = "2026-11-23 06:00:00 +0900 Wake \tDarkWake to FullWake from Deep Idle [CDNVA] : due to HID Activity"
        let t = PmsetRecovery.clockIn(unlockLog: unlockLine("10:00:00"), fromLog: wake, boot: nil, nineAM: nine,
                                      now: TestCalendar.date(15, 0), calendar: cal)
        XCTAssertEqual(t.timeIntervalSince(TestCalendar.date(10, 0)), 0.715, accuracy: 0.001)
    }

    func testRecovery_unlockLogEmptyOrYesterdayOnly_fallsBackToPmset() {
        let wake = "2026-11-23 09:40:00 +0900 Wake \tDarkWake to FullWake from Deep Idle [CDNVA] : due to HID Activity"
        XCTAssertEqual(PmsetRecovery.clockIn(unlockLog: "Timestamp\n", fromLog: wake, boot: nil, nineAM: nine,
                                             now: TestCalendar.date(11, 0), calendar: cal), TestCalendar.date(9, 40))
        XCTAssertEqual(PmsetRecovery.clockIn(unlockLog: unlockLine("23:00:00", day: "2026-11-22"), fromLog: wake, boot: nil,
                                             nineAM: nine, now: TestCalendar.date(11, 0), calendar: cal), TestCalendar.date(9, 40))
    }

    func testRecovery_bootedThisMorning_bootCountsEvenWhenUnlockLogExists() {
        // 실제 사례(2026-12-18): 8:42 부팅·로그인 → 잠자기 → 11:04 깨움·잠금 해제. 기준 10:00 → 10:00
        let ten = TestCalendar.date(10, 0)
        let wake = "2026-11-23 11:04:38 +0900 Wake \tDarkWake to FullWake from Deep Idle [CDNVA] : due to HID Activity"
        let t = PmsetRecovery.clockIn(unlockLog: unlockLine("11:04:43"), fromLog: wake, boot: TestCalendar.date(8, 42, 33),
                                      nineAM: ten, now: TestCalendar.date(17, 0), calendar: cal)
        XCTAssertEqual(t, ten)
        // 부팅이 어제면 후보가 아니다 → 첫 잠금 해제
        let t2 = PmsetRecovery.clockIn(unlockLog: unlockLine("11:04:43"), fromLog: wake,
                                       boot: TestCalendar.date(8, 42, 33, day: 22),
                                       nineAM: ten, now: TestCalendar.date(17, 0), calendar: cal)
        XCTAssertEqual(t2.timeIntervalSince(TestCalendar.date(11, 4, 43)), 0.715, accuracy: 0.001)
    }
}
