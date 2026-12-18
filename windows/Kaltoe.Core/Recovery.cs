// 사후 복구(docs/spec.md 2절 6번) — 시스템 로그 이벤트 중 출근 시각 고르기. 조회 자체는 앱 쪽.
namespace Kaltoe.Core;

public enum SystemEventKind
{
    /// 절전 해제 (Microsoft-Windows-Power-Troubleshooter, ID 1)
    Wake,
    /// 부팅 (Microsoft-Windows-Kernel-General, ID 12)
    Boot,
    /// 로그온 (Microsoft-Windows-Winlogon, ID 7001)
    Logon,
}

public sealed record SystemEvent(DateTime Time, SystemEventKind Kind);

public static class Recovery
{
    public static readonly TimeSpan Timeout = TimeSpan.FromSeconds(10);

    public const string PowerProvider = "Microsoft-Windows-Power-Troubleshooter";
    public const string KernelProvider = "Microsoft-Windows-Kernel-General";
    public const string WinlogonProvider = "Microsoft-Windows-Winlogon";

    /// 제공자·이벤트 ID 가 우리가 찾는 종류인지.
    public static SystemEventKind? Classify(string? provider, int eventId) => (provider, eventId) switch
    {
        (PowerProvider, 1) => SystemEventKind.Wake,
        (KernelProvider, 12) => SystemEventKind.Boot,
        (WinlogonProvider, 7001) => SystemEventKind.Logon,
        _ => null,
    };

    /// 조회 시작 시각: earliestStart 가 속한 날 0시. 9시 전에 켜고 계속 쓴 경우도 찾기 위해 그날 전체를 본다.
    public static DateTime QueryStart(DateTime earliestStart) => earliestStart.Date;

    /// 그날 0시~now (양끝 포함) 사이 가장 이른 이벤트 시각을 earliestStart 로 올려 맞춘다
    /// (9시 전에 켜고 계속 썼으면 9시 출근 — 평소 감지 규칙 2와 같다). 없으면 earliestStart.
    public static DateTime Pick(IEnumerable<SystemEvent> events, DateTime earliestStart, DateTime now)
    {
        var dayStart = QueryStart(earliestStart);
        DateTime? best = null;
        foreach (var e in events)
        {
            if (e.Time < dayStart || e.Time > now) continue;
            if (best is null || e.Time < best) best = e.Time;
        }
        return best is { } b && b > earliestStart ? b : earliestStart;
    }

    /// 조회 실패·타임아웃 때의 대체값: max(earliestStart, 앱 실행 시각).
    public static DateTime Fallback(DateTime earliestStart, DateTime launchedAt)
        => launchedAt > earliestStart ? launchedAt : earliestStart;

    /// 이벤트 로그 XPath 쿼리. 시각은 UTC 로 받는다.
    public static string BuildXPath(DateTime fromUtc, DateTime toUtc)
    {
        static string Ts(DateTime t) => t.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", System.Globalization.CultureInfo.InvariantCulture);
        return "*[System[(" +
               $"(Provider[@Name='{PowerProvider}'] and EventID=1) or " +
               $"(Provider[@Name='{KernelProvider}'] and EventID=12) or " +
               $"(Provider[@Name='{WinlogonProvider}'] and EventID=7001)" +
               $") and TimeCreated[@SystemTime>='{Ts(fromUtc)}' and @SystemTime<='{Ts(toUtc)}']]]";
    }
}
