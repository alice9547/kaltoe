using System.Diagnostics;
using System.IO;
using System.Windows.Threading;
using Kaltoe.Core;
using Microsoft.Win32;

namespace Kaltoe.App;

/// 설정 창이 컨트롤러에 요청하는 것.
internal interface ISettingsHost
{
    AppSettings CurrentSettings { get; }
    DateTime Today { get; }
    DateTime? TodayClockIn { get; }
    bool LaunchAtLogin { get; set; }
    void ApplySettings(AppSettings settings);
    /// 사용자 지정 사진 파일이 바뀌었다(고름·기본 사진으로) — 설정 값은 그대로여도 위젯·트레이 아이콘을 다시 만든다 (docs/spec.md 6-3절).
    void CustomPhotoChanged();
}

/// 앱 전체 배선: 엔진·저장·위젯·트레이·타이머·시스템 이벤트. UI 스레드에서만 쓴다.
internal sealed class AppController : ISettingsHost, IDisposable
{
    private readonly Dispatcher _dispatcher = System.Windows.Application.Current.Dispatcher;
    private readonly LaunchOptions _options;
    private readonly DemoScenario? _demo;
    private readonly Stopwatch _wall = Stopwatch.StartNew();   // 데모 가상 시계 + 애니메이션 시계

    private AppFile _file = new();
    private DayState _days = new();
    private WorkdayEngine? _engine;
    private IWidgetView? _widget;
    private TrayController? _tray;
    private SettingsWindow? _settingsWindow;
    private DispatcherTimer? _clockTimer;
    private DispatcherTimer? _animTimer;
    private WorkdaySnapshot _snapshot = WorkdaySnapshot.Waiting(DateTime.Now);
    private WidgetContextMenu? _widgetMenu;
    private bool _widgetVisible = true;
    /// 화면 잠금 중·절전 중. 이때는 보이지 않으므로 마스코트 애니메이션 타이머를 멈춘다(시간 계산 타이머는 그대로).
    /// 따로 기억한다 — 절전에서 깨어나도 잠금 화면이면 멈춘 채로 둔다.
    private bool _sessionLocked;
    private bool _suspended;
    private bool _hideNoticeShown;   // 숨김 안내 풍선은 실행당 한 번
    private bool _disposed;
    private bool _systemEventsHooked;

    public AppController(LaunchOptions options)
    {
        _options = options;
        if (options.IsDemo)
        {
            var widget = new WidgetSettings
            {
                Style = options.Style ?? WidgetStyle.Terminal,
                FontSize = options.FontSize ?? WidgetSizing.DefaultFontSize,
                Character = options.Character ?? MascotCharacter.Maltese,
                CustomPhoto = options.CustomPhotoPath is not null,
            };
            _demo = DemoScenario.Create(options.DemoName, DateTime.Today, widget, new PaySettings { Comprehensive = options.Comprehensive ?? new PaySettings().Comprehensive });
        }
    }

    private bool IsDemo => _demo is not null;

    private static DateTime Now() => DateTime.SpecifyKind(DateTime.Now, DateTimeKind.Unspecified);

    public AppSettings CurrentSettings => _engine?.Settings ?? _demo?.Settings ?? _file.Settings;
    public DateTime Today => DateTime.Today;
    public DateTime? TodayClockIn => _engine?.ClockInRecord(Now());

    public bool LaunchAtLogin
    {
        get => LoginItem.IsEnabled();
        set => SetLaunchAtLogin(value);
    }

    // ── 시작·종료 ──

    public void Start()
    {
        var firstRun = false;
        ApplyCustomPhotoArgument();
        if (IsDemo)
        {
            _file = new AppFile { Settings = _demo!.Settings };
        }
        else
        {
            firstRun = !File.Exists(AppPaths.Settings);
            _file = AppFile.Parse(FileIo.ReadOrNull(AppPaths.Settings));
            _days = DayState.Parse(FileIo.ReadOrNull(AppPaths.ClockIn));
            FirstRunSetup();

            _engine = new WorkdayEngine(_file.Settings, _days);
            _engine.StateChanged += SaveDays;
            _engine.RecoveryRequested += OnRecoveryRequested;
            _engine.Start(Now(), isLocked: false);   // 시작 시에는 잠기지 않은 것으로 가정
        }

        // 시작하면 항상 보인다(docs/spec.md 7절 1번): 파일에 남아 있는 예전 "숨김" 값은 무시하고, 다시 쓰지도 않는다.
        _widgetVisible = true;
        _file = _file with { Widget = _file.Widget with { Visible = true } };

        var actions = BuildTrayActions();
        TrayMenuState MenuState() => new(_snapshot, CurrentSettings, _widgetVisible, LoginItem.IsEnabled(), IsDemo);
        _tray = new TrayController(actions, MenuState);
        _widgetMenu = new WidgetContextMenu(actions, MenuState);

        _tray.SetCharacter(CurrentSettings.Widget.Character, CurrentSettings.Widget.CustomPhoto);
        CreateWidget(PlacementKind.Saved);
        HookSystemEvents();

        _animTimer = new DispatcherTimer(DispatcherPriority.Render, _dispatcher) { Interval = TimeSpan.FromMilliseconds(100) };
        _animTimer.Tick += (_, _) => _widget?.Animate(_wall.Elapsed.TotalSeconds);
        SyncAnimTimer();

        _clockTimer = new DispatcherTimer(DispatcherPriority.Normal, _dispatcher);
        _clockTimer.Tick += (_, _) => OnClockTick();
        OnClockTick();

        if (firstRun) _tray.ShowBalloon(LostWidgetNotices.Title, LostWidgetNotices.FirstRunBody);
        if (_options.OpenSettings) OpenSettings(allowDemo: true);   // QA 용 --settings
    }

    /// 확인용 `--custom-photo <경로>`(데모 전용): 그 사진을 사용자 지정 사진 처리로 돌려 이번 실행에만 쓴다(파일·설정은 저장하지 않는다).
    private void ApplyCustomPhotoArgument()
    {
        if (_options.CustomPhotoPath is not { } path) return;
        try { CustomPhotoStore.Current.UseTransient(CustomPhotoProcessor.Process(path).Image); }
        catch (Exception ex) { Log.Write($"--custom-photo 처리 실패({path}): {ex.Message}"); }
    }

    /// 실행 중에 앱이 다시 실행됐다(docs/spec.md 7절 2번): 위젯을 보이게 하고 기본 위치로 옮긴다. UI 스레드에서 호출.
    public void RevealWidget()
    {
        if (_disposed) return;
        _widgetVisible = true;
        // 현재 모양의 저장 위치를 지우고(기본 위치) 창을 새로 만든다 — 모양 바꿀 때와 같은 경로.
        _file = _file with
        {
            Widget = CurrentSettings.Widget.Style == WidgetStyle.Bubble
                ? _file.Widget with { BubbleRight = null, BubbleBottom = null }
                : _file.Widget with { X = null, Y = null },
        };
        CreateWidget(PlacementKind.Saved);
        SyncAnimTimer();
        SaveFile();
    }

    /// 첫 실행 때 한 번 로그인 시 자동 실행을 켠다(이후엔 메뉴/설정의 값을 따른다).
    private void FirstRunSetup()
    {
        if (_file.LaunchAtLoginInitialized)
        {
            LoginItem.RefreshPathIfEnabled();
            return;
        }
        // 등록에 실패하면(예: dotnet 으로 개발 실행 중) 표시하지 않고 다음 실행 때 다시 시도한다.
        if (!LoginItem.Set(true)) return;
        _file = _file with { LaunchAtLoginInitialized = true };
        SaveFile();
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        try
        {
            _clockTimer?.Stop();
            _animTimer?.Stop();
            UnhookSystemEvents();
            if (!IsDemo) { CaptureWidgetPosition(); SaveFile(); SaveDays(); }
            _settingsWindow?.Close();
            _widget?.CloseWidget();
            _widgetMenu?.Dispose();
            _tray?.Dispose();
        }
        catch (Exception ex) { Log.Write($"종료 처리 실패: {ex.Message}"); }
    }

    // ── 매초 ──

    private void OnClockTick()
    {
        if (_disposed) return;
        var now = Now();
        try
        {
            if (_engine is not null)
            {
                _engine.Tick(now);
                foreach (var n in _engine.TakeDueNotifications(now)) _tray?.ShowBalloon(n.Title, n.Body);
            }
            Render(now);
        }
        catch (Exception ex) { Log.Write($"틱 처리 실패: {ex}"); }

        // 다음 초 경계 직후에 깨어난다 — 매초 표시가 건너뛰거나 겹치지 않게.
        if (_clockTimer is not null)
            _clockTimer.Interval = TimeSpan.FromMilliseconds(Math.Clamp(1000 - now.Millisecond + 15, 20, 1015));
        _clockTimer?.Start();
    }

    private void Render(DateTime now)
    {
        _snapshot = _engine?.Snapshot(now) ?? _demo!.Snapshot(_wall.Elapsed);
        _tray?.SetTooltip(WidgetText.TrayLine(_snapshot));
        if (_widgetVisible) _widget?.Update(_snapshot, CurrentSettings);
    }

    // ── 위젯 ──

    private void CreateWidget(PlacementKind kind)
    {
        var s = CurrentSettings.Widget;
        (int X, int Y)? keep = kind == PlacementKind.KeepTopLeft ? _widget?.TopLeftPx : null;
        PlacementRequest request;
        if (kind == PlacementKind.KeepTopLeft && keep is { } k)
            request = new PlacementRequest(PlacementKind.KeepTopLeft, k.X, k.Y);
        else if (s.Style == WidgetStyle.Bubble)
            request = new PlacementRequest(PlacementKind.Saved, _file.Widget.BubbleRight, _file.Widget.BubbleBottom);
        else
            request = new PlacementRequest(PlacementKind.Saved, _file.Widget.X, _file.Widget.Y);

        if (_widget is not null)
        {
            _widget.Dropped -= OnWidgetDropped;
            _widget.HideRequested -= OnHideRequested;
            _widget.MenuRequested -= OnWidgetMenuRequested;
            _widget.CloseWidget();
        }

        var photo = CustomPhotoStore.Current.Resolve(s.CustomPhoto);   // 내장 사진 또는 사용자 지정 사진
        _widget = s.Style == WidgetStyle.Bubble
            ? new BubbleWidgetWindow(s.Character, s.FontSize, request, photo)
            : new TerminalWidgetWindow(s.Character, s.FontSize, request, photo);
        _widget.Dropped += OnWidgetDropped;
        _widget.HideRequested += OnHideRequested;
        _widget.MenuRequested += OnWidgetMenuRequested;
        _widget.Update(_snapshot, CurrentSettings);
        _widget.Animate(_wall.Elapsed.TotalSeconds);
        if (_widgetVisible) _widget.ShowWidget();
    }

    private void OnHideRequested() => SetWidgetVisible(false);

    private void OnWidgetMenuRequested(int screenX, int screenY)
    {
        if (!_disposed) _widgetMenu?.Show(screenX, screenY);
    }

    private void OnWidgetDropped()
    {
        CaptureWidgetPosition();
        SaveFile();
    }

    /// 지금 위젯의 위치를 현재 모양의 저장 칸에 옮겨 적는다(모양마다 따로).
    private void CaptureWidgetPosition()
    {
        if (_widget?.PositionToSave is not { } pos) return;
        _file = _file with
        {
            Widget = CurrentSettings.Widget.Style == WidgetStyle.Bubble
                ? _file.Widget with { BubbleRight = pos.X, BubbleBottom = pos.Y }
                : _file.Widget with { X = pos.X, Y = pos.Y },
        };
    }

    private void SetWidgetVisible(bool visible)
    {
        _widgetVisible = visible;   // 숨김은 이 실행 동안만 유지한다 — 파일에는 저장하지 않는다
        if (visible)
        {
            _widget?.Update(_snapshot, CurrentSettings);
            _widget?.ShowWidget();
            SyncAnimTimer();
        }
        else
        {
            CaptureWidgetPosition();
            _widget?.HideWidget();
            SyncAnimTimer();
            if (!_hideNoticeShown)
            {
                _hideNoticeShown = true;
                _tray?.ShowBalloon(LostWidgetNotices.Title, LostWidgetNotices.HiddenBody);
            }
        }
        SaveFile();
    }

    // ── 트레이 메뉴 동작 ──

    private TrayActions BuildTrayActions() => new()
    {
        ToggleWidget = () => SetWidgetVisible(!_widgetVisible),
        OpenSettings = OpenSettings,
        RedetectToday = () => { _engine?.RedetectToday(Now()); Render(Now()); },
        SetLaunchAtLogin = SetLaunchAtLogin,
        Quit = () => System.Windows.Application.Current.Shutdown(),
    };

    private void OpenSettings() => OpenSettings(allowDemo: false);

    /// 데모에서는 메뉴의 "설정…" 이 꺼져 있지만, 실행 인자 --settings 는 데모에서도 설정 창을 연다(값은 저장되지 않는다).
    private void OpenSettings(bool allowDemo)
    {
        if (IsDemo && !allowDemo) return;
        if (_settingsWindow is not null) { _settingsWindow.Activate(); return; }
        _settingsWindow = new SettingsWindow(this);
        _settingsWindow.Closed += (_, _) => _settingsWindow = null;
        _settingsWindow.Show();
        _settingsWindow.Activate();
    }

    private void SetLaunchAtLogin(bool enabled)
    {
        if (IsDemo) return;
        LoginItem.Set(enabled);
    }

    /// 설정 창에서 유효한 값이 들어왔다 — 저장하고 즉시 반영한다.
    public void ApplySettings(AppSettings next)
    {
        if (IsDemo || _engine is null) return;
        var previous = _engine.Settings;
        if (next == previous) return;

        _file = _file with { Settings = next };
        SaveFile();
        var now = Now();
        _engine.UpdateSettings(next, now);

        if (previous.Widget.Character != next.Widget.Character || previous.Widget.CustomPhoto != next.Widget.CustomPhoto)
            _tray?.SetCharacter(next.Widget.Character, next.Widget.CustomPhoto);
        if (previous.Widget != next.Widget)
        {
            // 모양이 바뀌면 그 모양의 저장 위치로, 글자 크기만 바뀌면 왼쪽 위 모서리를 유지한 채 다시 만든다.
            if (previous.Widget.Style != next.Widget.Style) CaptureWidgetPositionFor(previous.Widget.Style);
            CreateWidget(previous.Widget.Style != next.Widget.Style ? PlacementKind.Saved : PlacementKind.KeepTopLeft);
            SyncAnimTimer();
        }
        Render(now);
    }

    public void CustomPhotoChanged()
    {
        if (_disposed || IsDemo) return;
        var w = CurrentSettings.Widget;
        _tray?.SetCharacter(w.Character, w.CustomPhoto);
        if (w.Character != MascotCharacter.Photo) return;      // 다른 캐릭터는 사진을 쓰지 않으므로 다시 만들 필요가 없다
        CreateWidget(PlacementKind.KeepTopLeft);
        SyncAnimTimer();
        Render(Now());
    }

    /// 모양을 바꾸기 직전, 떠나는 모양의 위치를 저장 칸에 적는다.
    private void CaptureWidgetPositionFor(WidgetStyle style)
    {
        if (_widget?.PositionToSave is not { } pos) return;
        _file = _file with
        {
            Widget = style == WidgetStyle.Bubble
                ? _file.Widget with { BubbleRight = pos.X, BubbleBottom = pos.Y }
                : _file.Widget with { X = pos.X, Y = pos.Y },
        };
        SaveFile();
    }

    // ── 저장 ──

    private void SaveFile()
    {
        if (!IsDemo) FileIo.WriteAtomic(AppPaths.Settings, _file.ToJson());
    }

    private void SaveDays()
    {
        if (!IsDemo) FileIo.WriteAtomic(AppPaths.ClockIn, _days.ToJson());
    }

    // ── 사후 복구 ──

    private async void OnRecoveryRequested(RecoveryRequest request)
    {
        try
        {
            var result = await RecoveryQuery.RunAsync(request);   // 이 UI 스레드로 돌아온다
            if (_disposed || _engine is null) return;
            var now = Now();
            _engine.FinishRecovery(request.Token, result, now);
            Render(now);
        }
        catch (Exception ex) { Log.Write($"사후 복구 처리 실패: {ex}"); }
    }

    // ── 잠금·깨어남 감지 ──

    private void HookSystemEvents()
    {
        if (IsDemo || _systemEventsHooked) return;
        SystemEvents.SessionSwitch += OnSessionSwitch;
        SystemEvents.PowerModeChanged += OnPowerModeChanged;
        _systemEventsHooked = true;
    }

    /// 마스코트 애니메이션은 위젯이 보이고 화면이 잠겨 있지 않을 때만 돈다.
    /// 움직임은 실제 경과 시간(_wall)으로 계산하므로 멈췄다 다시 돌아도 어긋나지 않는다.
    private void SyncAnimTimer()
    {
        if (_animTimer is null) return;
        if (_widgetVisible && !_sessionLocked && !_suspended) _animTimer.Start(); else _animTimer.Stop();
    }

    private void UnhookSystemEvents()
    {
        if (!_systemEventsHooked) return;
        SystemEvents.SessionSwitch -= OnSessionSwitch;
        SystemEvents.PowerModeChanged -= OnPowerModeChanged;
        _systemEventsHooked = false;
    }

    // SystemEvents 는 다른 스레드에서 올 수 있다 — UI 스레드로 넘긴다.
    private void OnSessionSwitch(object sender, SessionSwitchEventArgs e)
    {
        _dispatcher.BeginInvoke(() =>
        {
            if (_disposed || _engine is null) return;
            var now = Now();
            switch (e.Reason)
            {
                case SessionSwitchReason.SessionLock: _engine.NoteLocked(now); _sessionLocked = true; break;
                case SessionSwitchReason.SessionUnlock: _engine.NoteUnlocked(now); _sessionLocked = false; _suspended = false; break;   // 잠금을 풀었으면 깨어 있다 (Resume 을 놓친 경우 대비)
                case SessionSwitchReason.SessionLogon: _engine.NoteActivation(now); _sessionLocked = false; _suspended = false; break;
                default: return;
            }
            SyncAnimTimer();
            Render(now);
        });
    }

    private void OnPowerModeChanged(object sender, PowerModeChangedEventArgs e)
    {
        if (e.Mode == PowerModes.Suspend)
        {
            _dispatcher.BeginInvoke(() =>
            {
                if (_disposed) return;
                _suspended = true;
                SyncAnimTimer();
            });
            return;
        }
        if (e.Mode != PowerModes.Resume) return;
        _dispatcher.BeginInvoke(() =>
        {
            if (_disposed || _engine is null) return;
            _suspended = false;     // 잠금 화면으로 깨어났으면 _sessionLocked 가 계속 멈춰 둔다
            SyncAnimTimer();
            var now = Now();
            _engine.NoteActivation(now);
            Render(now);
        });
    }
}
