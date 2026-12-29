using System.Windows.Shell;
using System.Windows.Interop;
using System.Windows.Automation.Peers;
using System.Runtime.InteropServices;


namespace TrailDesktop;

public partial class App : Application
{
    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        var shell = new Shell(e.Args);
        MainWindow = shell.Window;
        MainWindow.Show();
    }
}

sealed partial class Shell
{
    public readonly Window Window;
    readonly List<Device> devices = [];
    Device? device;
    int theme, filter;
    bool showInspector = true;
    bool? expanded;
    readonly Grid root = new(), body = new(), center = new(), inspector = new(), nav = new(), overlay = new();
    readonly Border mainArea = Box(null, Layer, 8, Edge);
    readonly ColumnDefinition navWidth = new(), toolsWidth = new();
    readonly DispatcherTimer notification = new() { Interval = TimeSpan.FromSeconds(2.4) };
    readonly Border toast = Box(null, "SolidBackgroundFillColorSecondaryBrush", 7, Edge);
    TextBox search = null!;
    StackPanel deviceList = new();
    string query = "";
    int layout = -1;
    double Width => root.ActualWidth > 0 ? root.ActualWidth : Window.Width;
    bool Compact => Width < 850 || !(expanded ?? Width >= 1130);
    bool OverlayTools => Width - (Compact ? 60 : 280) < 840;
    bool InspectorOpen => device is { Eligible: true } or { Occupied: true } && showInspector && !OverlayTools;
    double CenterWidth => Width - (Compact ? 60 : 280) - (InspectorOpen ? 452 : 49);
    static readonly Thickness Zero = new(0);

    public Shell(string[] args)
    {
        startupScenarios = ScenarioPaths(args);
        LoadPreferences();
        var work = SystemParameters.WorkArea;
        Window = new Window
        {
            Title = T("brand"),
            Icon = new BitmapImage(new Uri("pack://application:,,,/Assets/Trail.ico")),
            Width = Math.Min(1440, work.Width - 32),
            Height = Math.Min(900, work.Height - 36),
            MinWidth = 620,
            MinHeight = 470,
            WindowStartupLocation = WindowStartupLocation.CenterScreen,
            FontFamily = new FontFamily("Segoe UI Variable Text, Segoe UI"),
            FontSize = 14,
            UseLayoutRounding = true,
            SnapsToDevicePixels = true,
            Content = root
        };
        TextOptions.SetTextFormattingMode(Window, TextFormattingMode.Display);
        WindowChrome.SetWindowChrome(Window, new WindowChrome
        {
            CaptionHeight = 42,
            ResizeBorderThickness = new Thickness(6),
            CornerRadius = new CornerRadius(0),
            GlassFrameThickness = Zero,
            UseAeroCaptionButtons = false
        });
        Window.SetResourceReference(Control.ForegroundProperty, Ink);
        Window.SourceInitialized += (_, _) =>
        {
            ApplyTheme();
            ((HwndSource)PresentationSource.FromVisual(Window)).AddHook(CaptionHitTest);
        };
        Window.StateChanged += (_, _) => { root.Margin = Window.WindowState == WindowState.Maximized ? new Thickness(7) : Zero; Title(); };
        Window.PreviewKeyDown += KeyDown;
        Window.Activated += (_, _) => _ = RefreshAgentsAsync();
        PrepareDisplay();
        mirrorHost.SizeChanged += (_, _) => FitVisibleDisplay();
        Window.Loaded += (_, _) =>
        {
            Connect();
            if (!welcomed && startupScenarios.Length == 0) Welcome();
        };
        Window.Closed += (_, _) => Shutdown();
        root.RowDefinitions.Add(new() { Height = new GridLength(48) });
        root.RowDefinitions.Add(new());
        root.Children.Add(body); Grid.SetRow(body, 1);
        body.ColumnDefinitions.Add(navWidth); body.ColumnDefinitions.Add(new());
        body.Children.Add(nav); body.Children.Add(mainArea); Grid.SetColumn(mainArea, 1);
        mainArea.CornerRadius = new CornerRadius(8, 0, 0, 0);
        mainArea.BorderThickness = new Thickness(1, 1, 0, 0);
        workbench = Layers(center, inspector);
        workbench.ColumnDefinitions.Add(new()); workbench.ColumnDefinitions.Add(toolsWidth);
        Grid.SetColumn(inspector, 1); mainArea.Child = Layers(workbench,library);
        body.Children.Add(overlay); Grid.SetColumnSpan(overlay, 2);
        overlay.Visibility = Visibility.Collapsed;
        toast.Place(H.Center, V.Bottom).MarginOf(0, 0, 0, 76);
        toast.Visibility = Visibility.Collapsed;
        root.Children.Add(toast); Grid.SetRow(toast, 1); Panel.SetZIndex(toast, 5);
        notification.Tick += (_, _) => { toast.Visibility = Visibility.Collapsed; notification.Stop(); };
        root.SizeChanged += (_, _) =>
        {
            int mode = (Width >= 1130 ? 1 : 0) + (OverlayTools ? 2 : 0) + (CenterWidth >= 632 ? 4 : 0) + (CenterWidth >= 470 ? 8 : 0) + (Width < 850 ? 16 : 0) + (CenterWidth > 405 ? 32 : 0) + (CenterWidth >= 500 ? 64 : 0) + (CenterWidth >= 480 ? 128 : 0);
            if (mode == layout) return;
            layout = mode;
            if (drawerNav || drawerTools != null) Dismiss();
            if (Width < 850) expanded = null;
            Refresh();
        };
        Refresh();
    }

    [DllImport("dwmapi.dll")]
    static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);

    void ApplyTheme()
    {
#pragma warning disable WPF0001
        Application.Current.ThemeMode = theme switch { 1 => ThemeMode.Light, 2 => ThemeMode.Dark, _ => ThemeMode.System };
#pragma warning restore WPF0001
        var hwnd = new WindowInteropHelper(Window).Handle;
        if (hwnd == IntPtr.Zero) return;
        if (SystemParameters.HighContrast || !OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22621))
        { root.Fill(Base); return; }
        var source = HwndSource.FromHwnd(hwnd);
        var mica = 2;
        if (DwmSetWindowAttribute(hwnd, 38, ref mica, sizeof(int)) == 0 && source?.CompositionTarget != null)
        {
            source.CompositionTarget.BackgroundColor = Colors.Transparent;
            Window.Background = Brushes.Transparent;
            root.Background = Brushes.Transparent;
        }
        else root.Fill(Base);
    }

    Button? maximize;
    // Let the Windows shell offer Snap Layouts over the maximize button.
    IntPtr CaptionHitTest(IntPtr hwnd, int message, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        const int HitTest = 0x84, NonClientLeftDown = 0xA1, MaxButton = 9;
        if (maximize == null || !maximize.IsVisible) return IntPtr.Zero;
        if (message == HitTest)
        {
            long raw = lParam.ToInt64();
            var point = maximize.PointFromScreen(new Point((short)raw, (short)(raw >> 16)));
            if (new Rect(maximize.RenderSize).Contains(point))
            {
                maximize.Fill(Hover); handled = true; return MaxButton;
            }
            maximize.ClearValue(Control.BackgroundProperty);
        }
        if (message == NonClientLeftDown && wParam == MaxButton)
        {
            handled = true;
            maximize.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        }
        return IntPtr.Zero;
    }

    Grid? titleRow;
    void Title()
    {
        if (titleRow != null) root.Children.Remove(titleRow);
        var navButton = Tool("sidebar-left", T("open.nav"), ToggleNav);
        WindowChrome.SetIsHitTestVisibleInChrome(navButton, true);
        var logo = new Image { Source = new BitmapImage(new Uri("pack://application:,,,/Assets/Trail.png")) }.Size(17, 17);
        var titlePanel = Line(navButton, logo.MarginOf(12), Txt(T("brand"), 13).MarginOf(12)).MarginOf(4);
        var max = Window.WindowState == WindowState.Maximized;
        Button Caption(string key, string code, Action act)
        {
            var label = Txt(code, 10); label.FontFamily = new FontFamily("Segoe MDL2 Assets");
            var b = Btn(label, act, T(key)).Size(46, 32).Place(H.Center, V.Top);
            WindowChrome.SetIsHitTestVisibleInChrome(b, true);
            return b;
        }
        var close = Caption("action.close", "\uE8BB", Window.Close); close.Tag = "Close";
        maximize = Caption(max ? "restore" : "maximize", max ? "\uE923" : "\uE922", () =>
        {
            if (max) SystemCommands.RestoreWindow(Window); else SystemCommands.MaximizeWindow(Window);
        });
        titleRow = Layers(titlePanel, Line(Caption("minimize", "\uE921", () => SystemCommands.MinimizeWindow(Window)),
            maximize, close).Place(H.Right, V.Top));
        root.Children.Add(titleRow);
        Window.Title = T("brand");
    }

    void Refresh()
    {
        Title();
        navWidth.Width = new GridLength(Compact ? 60 : 280);
        toolsWidth.Width = new GridLength(InspectorOpen ? 452 : 49);
        Navigation(); Mirror(); RefreshInspector();
        if (inLibrary) DrawGallery();
    }
    void ToggleNav()
    {
        if (overlay.IsVisible) { Dismiss(); return; }
        if (Width < 850) { ShowDevices(); return; }
        expanded = Compact;
        Refresh();
    }
    void ToggleInspector()
    {
        if (!Inspectable) return;
        if (OverlayTools) { ShowTools(); return; }
        showInspector = !showInspector; Refresh();
    }
    void KeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape && overlay.IsVisible) { Dismiss(); e.Handled = true; return; }
        if(overlay.IsVisible)return;
        if(e.Key==Key.F1){Welcome();e.Handled=true;return;}
        if (inLibrary && GalleryKeys(e)) return;
        if (Keyboard.Modifiers != ModifierKeys.Control) return;
        switch (e.Key)
        {
            case Key.OemComma: Settings();break;
            case Key.O: OpenScenario();break;
            case Key.F:
                if (Width < 850) ShowDevices();
                else { expanded = true; Refresh(); }
                search.Focus(); search.SelectAll(); break;
            case Key.I: ToggleInspector(); break;
            case Key.B: ToggleNav(); break;
            case Key.S: if (!inLibrary && CanUse) Screenshot(); break;
            case Key.R: if (!inLibrary && CanUse) Record(); break;
            default: return;
        }
        e.Handled = true;
    }
    void Notify(string message)
    {
        toast.Child = Txt(message, 14, true).MarginOf(18, 10, 18, 10);
        toast.Visibility = Visibility.Visible; notification.Stop(); notification.Start();
        AutomationProperties.SetLiveSetting(toast, AutomationLiveSetting.Polite);
    }
    void Copy(string text)
    {
        try { Clipboard.SetText(text); Notify(T("copied")); }
        catch (COMException ex) { System.Diagnostics.Debug.WriteLine(ex); Notify(T("copy.error")); }
    }
}
