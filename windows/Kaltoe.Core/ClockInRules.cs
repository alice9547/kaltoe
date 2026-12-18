// 유동 모드 출근 규칙(docs/spec.md 2절)의 순수 판단 함수.
namespace Kaltoe.Core;

public static class ClockInRules
{
    /// 판정에 쓰는 기준 시각. 적용을 끄면 0시(= 기준 없음: max(0시, 첫 사용) = 첫 사용).
    public static TimeOnly EffectiveEarliestStart(FlexibleSettings f) => f.EarliestStartEnabled ? f.EarliestStart : TimeOnly.MinValue;

    /// 규칙 2: 오늘 처음 쓰기 시작한 시각(첫 사용 시각) 갱신.
    /// - 이미 오늘 첫 사용 시각이 있으면 그대로 (잠갔다 다시 풀어도 바뀌지 않는다).
    /// - 없으면 화면이 잠기지 않았을 때만 정한다: 활성화 시각(오늘 0시 이전이면 0시, 미래면 지금).
    public static DateTime? FirstUse(DateTime? current, DateTime activation, bool isLocked, DateTime now)
    {
        if (current is { } c && c.Date == now.Date) return c;
        if (isLocked) return null;
        var act = activation < now ? activation : now;
        return act > now.Date ? act : now.Date;
    }

    /// 규칙 2·3: 지금 출근으로 기록할 시각. 기록하면 안 되는 상황이면 null.
    /// - 지금 &lt; 오늘 earliestStart → null (규칙 3)
    /// - 오늘 아직 쓰기 시작하지 않음(첫 사용 시각 없음) → null
    /// - 그 외 → max(earliestStart, 첫 사용 시각). earliestStart 전에 한 번 풀었으면
    ///   earliestStart 순간에 잠겨 있어도 earliestStart 로 기록한다.
    public static DateTime? Decide(DateTime now, DateTime? firstUse, TimeOnly earliestStart)
    {
        var earliest = now.Date + earliestStart.ToTimeSpan();
        if (now < earliest || firstUse is not { } f || f.Date != now.Date) return null;
        var used = f < now ? f : now;
        return used > earliest ? used : earliest;
    }
}
