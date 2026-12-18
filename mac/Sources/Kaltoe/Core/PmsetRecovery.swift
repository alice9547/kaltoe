// 사후 복구 — 통합 로그의 잠금 해제 기록(없으면 `pmset -g log` 의 "사용자가 깨운" 시각)에서 오늘 첫 시각을 찾는다.
import Foundation

enum PmsetLogParser {
    /// 로그에서 전체 깨어남(FullWake) 시각을 모두 뽑는다 (로그 순서대로).
    ///
    /// 이 맥의 실제 형식 (구분: 시각 / 카테고리 / 설명, 카테고리 뒤는 공백·탭):
    ///   `2026-11-23 13:27:17 +0900 Wake   \tDarkWake to FullWake from Deep Idle [CDNVA] : due to HID Activity ...`
    ///   `2026-11-23 12:38:36 +0900 Wake   \tWake from Deep Idle [CDNVA] : due to ... HID Activity ...`
    /// 카테고리가 정확히 `Wake` 인 줄만 채택한다. 제외되는 줄:
    ///   - `DarkWake` 카테고리 (화면이 켜지지 않는 백그라운드 깨어남)
    ///   - `Wake Requests`, `WakeDetails`, `WakeTime` 등 이름만 비슷한 다른 카테고리
    static func fullWakeTimes(in log: String) -> [Date] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"

        var result: [Date] = []
        log.enumerateLines { line, _ in
            // 시각 부분 "2026-11-23 13:27:17 +0900" 은 25자, 뒤에 공백 1칸.
            guard line.utf8.count > 30, line.hasPrefix("20") else { return }
            let timestamp = line.prefix(25)
            let rest = line.dropFirst(26)
            guard rest.hasPrefix("Wake") else { return }
            let afterCategory = rest.dropFirst(4)
            // 카테고리가 "Wake" 로 정확히 끝나야 한다 (WakeTime, WakeDetails 제외).
            guard let sep = afterCategory.first, sep == " " || sep == "\t" else { return }
            let description = afterCategory.drop(while: { $0 == " " || $0 == "\t" })
            // "Wake Requests" 는 카테고리 이름 자체가 두 단어라 설명이 "Requests" 로 시작한다.
            guard description.hasPrefix("DarkWake to FullWake")
                    || description.hasPrefix("Wake from")
                    || description.hasPrefix("FullWake") else { return }
            if let date = formatter.date(from: String(timestamp)) {
                result.append(date)
            }
        }
        return result
    }
}

/// 통합 로그(`log show`)의 잠금 해제 줄에서 시각을 뽑는다.
/// 실제 형식 (`--style compact`, 시각은 로컬, 시간대 표기 없음):
///   `2026-12-18 09:18:09.715 Df loginwindow[410:1204] [com.apple.loginwindow.logging:Standard] -[LWScreenLock sendScreenUnlockedNotification] |      sendNotificationOf kScreenIsUnlocked`
/// 잠금을 한 번 풀 때 같은 시각 줄이 여러 개 나올 수 있다(중복은 그대로 둬도 min 에는 영향 없음).
enum UnlockLogParser {
    static let marker = "sendScreenUnlockedNotification"

    static func unlockTimes(in log: String, timeZone: TimeZone = .current) -> [Date] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        var result: [Date] = []
        log.enumerateLines { line, _ in
            guard line.utf8.count > 23, line.hasPrefix("20"), line.contains(marker) else { return }
            if let date = formatter.date(from: String(line.prefix(23))) { result.append(date) }
        }
        return result
    }
}

enum PmsetRecovery {
    /// 복구 시각 결정 (순수 함수).
    /// 오늘 부팅했으면 부팅 시각은 항상 후보다 — 부팅 뒤 로그인은 잠금 해제 기록에 남지 않는다.
    /// 1순위: 오늘 0시 ~ 지금 사이의 실제 잠금 해제 시각(통합 로그)이 있으면 그것과 부팅 시각 중 가장 이른 것.
    /// 2순위(잠금 해제 기록을 못 읽었거나 없음): FullWake 와 부팅 시각 중 가장 이른 것.
    /// 고른 시각을 earliestStart 로 올려 맞춘다(그 전에 풀었으면 earliestStart). 후보가 없으면 earliestStart.
    static func clockIn(unlockLog: String? = nil, fromLog log: String, boot: Date?, nineAM: Date, now: Date,
                        calendar: Calendar) -> Date {
        let dayStart = calendar.startOfDay(for: nineAM)
        func today(_ d: Date) -> Bool { d >= dayStart && d <= now }
        let bootToday = boot.flatMap { today($0) ? $0 : nil }
        if let unlockLog,
           let first = UnlockLogParser.unlockTimes(in: unlockLog, timeZone: calendar.timeZone).filter(today).min() {
            return max(nineAM, min(first, bootToday ?? first))
        }
        var candidates = PmsetLogParser.fullWakeTimes(in: log).filter(today)
        if let bootToday { candidates.append(bootToday) }
        return max(nineAM, candidates.min() ?? nineAM)
    }

    /// `pmset -g log` 제한 시간.
    static let timeout: TimeInterval = 10
    /// `log show` 는 하루치를 훑느라 15~20초 걸린다.
    static let unlockLogTimeout: TimeInterval = 60

    /// 실제 실행: 백그라운드에서 잠금 해제 로그와 `pmset -g log` 를 함께 읽고 메인 스레드로 결과를 돌려준다.
    /// 둘 다 실패하면 nil. 잠금 해제 로그만 실패하면 pmset 기록으로 정한다.
    static func runLive(nineAM: Date, now: Date, completion: @escaping (Date?) -> Void) {
        let calendar = Calendar.current
        let group = DispatchGroup()
        var unlockLog: String?
        var pmsetLog: String?
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            unlockLog = readUnlockLog(since: calendar.startOfDay(for: nineAM))
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            pmsetLog = run("/usr/bin/pmset", ["-g", "log"], timeout: timeout)
            group.leave()
        }
        group.notify(queue: .main) {
            guard unlockLog != nil || pmsetLog != nil else { return completion(nil) }
            completion(clockIn(unlockLog: unlockLog, fromLog: pmsetLog ?? "", boot: SystemInfo.bootTime(),
                               nineAM: nineAM, now: now, calendar: calendar))
        }
    }

    private static func readUnlockLog(since start: Date) -> String? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return run("/usr/bin/log", [
            "show", "--start", formatter.string(from: start), "--style", "compact",
            "--predicate", "process == \"loginwindow\" AND eventMessage CONTAINS \"\(UnlockLogParser.marker)\"",
        ], timeout: unlockLogTimeout)
    }

    /// 프로그램을 한 번 실행해 표준 출력을 돌려준다. 실행 실패·종료 코드 0 아님·제한 시간 초과면 nil.
    private static func run(_ path: String, _ arguments: [String], timeout: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            NSLog("Kaltoe: \(path) 실행 실패: \(error)")
            return nil
        }

        let lock = NSLock()
        var timedOut = false
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
            lock.lock(); defer { lock.unlock() }
            if process.isRunning {
                timedOut = true
                process.terminate()
            }
        }
        // 파이프가 가득 차 멈추지 않도록 끝까지 읽는다 (terminate 되면 EOF).
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        lock.lock(); defer { lock.unlock() }
        if timedOut {
            NSLog("Kaltoe: \(path) 타임아웃(\(Int(timeout))초)")
            return nil
        }
        guard process.terminationStatus == 0 else {
            NSLog("Kaltoe: \(path) 종료 코드 \(process.terminationStatus)")
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }
}
