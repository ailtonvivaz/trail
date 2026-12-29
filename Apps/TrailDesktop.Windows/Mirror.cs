namespace TrailDesktop;

sealed partial class Shell
{
    readonly Grid mirrorHost = new();

    void Mirror()
    {
        if (mirrorHost.Parent is Panel previousHost) previousHost.Children.Remove(mirrorHost);
        if (surface.Parent is DeviceView oldView) oldView.Release();
        (takeButton, holderPill) = (null, null);
        if (mirrorHost.Parent is Window hostWindow) hostWindow.Content = null;
        center.Children.Clear();
        mirrorHost.Children.Clear();
        if (device == null)
        {
            var title = connectionIssue ?? T(connecting ? "connection.wait" : devices.Count > 0 ? "select.prompt" : "empty");
            var panel = Stack(Icon("devices", 48, Muted), Txt(title, 18, true).MarginOf(0, 16, 0, 10));
            if (connectionIssue != null && !connecting)
                panel.Children.Add(ActionButton("retry", Connect, true).Place(H.Center));

            if (!connecting && client != null)
                panel.Children.Add(ActionButton("sidebar.add_device", NewDevice, true).Place(H.Center).MarginOf(0, 14));
            center.Children.Add(panel.Place(H.Center));
            return;
        }

        var target = device;
        var actions = Line();
        if (target.Eligible)
        {
            actions.Children.Add(Tool(detached == null ? "detach-window" : "attach-window",
                T(detached == null ? "window.detach" : "window.attach"), Detach));
        }
        actions.Children.Add(Tool("sidebar-right", T("open.tools"), ToggleInspector));
        var more = Tool("more", T("more"), () => { });
        more.Click += (_, _) =>
        {
            var menu = DeviceMenu(target);
            menu.Items.Add(new Separator());
            menu.Items.Add(Option(T("command.open_scenario"), "scenario", OpenScenario));
            menu.Items.Add(Option(T("command.welcome"), "help", Welcome));
            Drop(more, menu);
        };
        actions.Children.Add(more);
        var head = Stack(Pair(Txt(target.Name, 20, true), actions).MarginOf(22, 6, 10, 6), Rule());
        if (!target.Eligible && !target.Occupied)
        {
            var message = target.State switch
            {
                "off" => "device.off",
                "starting" or "opening" or "stopping" or "reconnecting" or "inUseByOtherTrail" => "connection.wait",
                "connected" => "device.connected",
                _ => "offline"
            };
            var state = Stack(Icon(target.Glyph, 56, Muted), Txt(T(message), 18, true).Place(H.Center).MarginOf(0, 14, 0, 14));
            if (target.State == "off" && !target.Physical)
                state.Children.Add(ActionButton("device.start.action", () => Execute(target, "/v0/device-starts", new { deviceId = target.Id }), true).Place(H.Center));
            if (target.State == "connected" && target.Physical)
                state.Children.Add(ActionButton("device.use", () => Execute(target, "/v0/device-uses", new { deviceId = target.Id }), true).Place(H.Center));
            center.Children.Add(Above(head, state.Place(H.Center)));
            return;
        }
        if (detached != null)
        {
            detached.Content = mirrorHost;
            center.Children.Add(Above(head, Stack(Icon("detached-window", 44, Muted),
                ActionButton("window.attach", Detach).MarginOf(0, 14)).Place(H.Center)));
        }
        else center.Children.Add(Above(head, mirrorHost));
        // Take Over stays at hand whatever the other Trail's picture does.
        void Waiting(params UIElement[] notice)
        {
            var column = Stack(notice);
            if (target.Held) column.Children.Add(Controls(target).MarginOf(0, 24));
            mirrorHost.Children.Add(column.Place(target.Held ? H.Stretch : H.Center));
            foreach (var item in notice.OfType<FrameworkElement>()) item.HorizontalAlignment = H.Center;
        }
        if (streamIssue != null)
        {
            Waiting(Txt(streamIssue), ActionButton("retry", () => Select(target, true), true).Place(H.Center).MarginOf(0, 12));
            return;
        }
        if (!streamReady && !(target.TakingOver && display.Source != null))
        {
            Waiting(new ProgressBar { IsIndeterminate = true, Width = 150 },
                Txt(T(target.TakingOver ? "surface.taking_over" : "video.wait")).Place(H.Center).MarginOf(0, 10));
            return;
        }

        var stage = new Grid { Margin = new Thickness(12, 16, 12, 16) };
        stage.RowDefinitions.Add(new() { Height = GridLength.Auto });
        stage.RowDefinitions.Add(new() { Height = GridLength.Auto });
        stage.RowDefinitions.Add(new() { Height = GridLength.Auto });
        stage.VerticalAlignment = V.Center;
        var top = ApplicationPill(target);
        Grid.SetRow(top, 0);
        stage.Children.Add(top);
        var bottom = Controls(target);
        Grid.SetRow(bottom, 2);
        Panel.SetZIndex(bottom, 5);
        stage.Children.Add(bottom);

        var ring = target.Held ? "OtherTrailBrush" : Running ? Accent : target.Agent ? "CliBrush" : null;
        var view = new DeviceView(VisibleFrame(target), surface, screenCorner, ring) { Margin = new Thickness(6, 16, 6, 16) };
        Grid.SetRow(view, 1);
        stage.Children.Add(view);
        if (target.TakingOver)
        {
            var notice = Stack(new ProgressBar { IsIndeterminate = true, Width = 120 },
                Txt(T("surface.taking_over"), 14, true).Place(H.Center).MarginOf(0, 12));
            var card = Box(notice.MarginOf(24, 20, 24, 18), "SolidBackgroundFillColorSecondaryBrush", 8, Edge).Place(H.Center);
            Grid.SetRow(card, 1);
            stage.Children.Add(card);
        }
        mirrorHost.Children.Add(stage);
        FitDisplay(view);
    }

    void FitVisibleDisplay()
    {
        if (surface.Parent is DeviceView view) FitDisplay(view);
    }

    void FitDisplay(DeviceView view)
    {
        if (display.Source is not BitmapSource image) return;
        if (view.Parent is not Grid { Parent: Grid host }) return;
        if (host.ActualHeight <= 0 || host.ActualWidth <= 0) return;
        var available = new Size(Math.Max(24, host.ActualWidth - 36), Math.Max(44, host.ActualHeight - 32 - 44 - 44 - 32));
        view.Fit(new Size(image.PixelWidth, image.PixelHeight), available, ViewTurns);
    }

    static Grid ControlPill(params UIElement[] controls)
    {
        var background = Box(null, "ControlSolidFillColorDefaultBrush", 8, Edge);
        var row = Layers(background, Line(controls).MarginOf(4, 4, 4, 4));
        row.Height = 44;
        return row.Place(H.Center).MarginOf(4, 0, 4);
    }

    FrameworkElement Controls(Device target)
    {
        Button Press(string icon, string key, Action action)
        {
            var b = Tool(icon, T(key), action);
            b.MinWidth = 36;
            return b.Size(36, 36);
        }
        if (target.Held)
            return HolderControls(target.HolderName, "person-using", "OtherTrailBrush", () => TakeOver(target), null);
        var capture = ControlPill(Press("screenshot", "command.screenshot", Screenshot),
            Press(Recording ? "stop" : "record", Recording ? "command.stop_recording" : "command.record_screen", Record));
        if (Running)
        {
            var run = RunBar();
            var row = new Grid { MaxWidth = 612, HorizontalAlignment = H.Stretch };
            row.ColumnDefinitions.Add(new());
            row.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
            Grid.SetColumn(capture, 1);
            row.Children.Add(run);
            row.Children.Add(capture);
            return row;
        }
        if (target.Agent)
        {
            var name = target.Controller.Field("client").Str("name");
            if (name == "") name = target.Controller.Field("client").Str("kind");
            return HolderControls(name, "agent", "CliBrush",
                () => Execute(target, "/v0/device-control-releases", new { deviceId = target.Id }), capture);
        }
        var keys = new List<UIElement> { Press("home", "command.home", () => Command("home")) };
        if (target.Android) keys.Add(Press("back", "command.back", () => Command("back")));
        keys.Add(Press("app-switcher", target.Android ? "input.recents" : "input.app_switcher", () => Command("appSwitcher")));
        var rotate = Press("rotate-portrait", "input.rotate_right", () => Rotate(Keyboard.Modifiers.HasFlag(ModifierKeys.Alt) ? -1 : 1));
        rotate.RenderTransformOrigin = new Point(.5, .5);
        rotate.RenderTransform = new RotateTransform(90 * PhysicalTurns);
        var line = new WrapPanel { HorizontalAlignment = H.Center };
        line.Children.Add(ControlPill(keys.ToArray()));
        line.Children.Add(ControlPill(rotate));
        line.Children.Add(capture);
        if (!CanUse) line.IsEnabled = false;
        return line;
    }

    MenuItem HardwareButtons(Device target)
    {
        var channel = stream;
        var menu = new MenuItem
        {
            Header = T("device.buttons"),
            Icon = Icon("hardware-buttons", 16),
            IsEnabled = channel != null && CanUse && target == device
        };
        void Add(string title, string glyph, string button)
        {
            menu.Items.Add(Option(T(title), glyph, () =>
            {
                if (channel == null || stream != channel || device != target || !CanUse) return;
                FinishScroll();
                channel.PressButton(button);
            }));
        }
        Add("device.button.volume_up", "volume-up", "volumeUp");
        Add("device.button.volume_down", "volume-down", "volumeDown");
        Add("device.button.power", "side-button", "power");
        return menu;
    }

    void Detach()
    {
        if (detached != null) { detached.Close(); return; }
        if (!CanUse) return;
        detached = new Window
        {
            Title = device!.Name, Owner = Window, Width = 470, Height = Window.ActualHeight, MinWidth = 310, MinHeight = 370,
            WindowStartupLocation = WindowStartupLocation.CenterOwner
        };
        detached.Closed += (_, _) =>
        {
            if (detached == null) return;
            detached.Content = null;
            detached = null;
            if (!lifetime.IsCancellationRequested) Mirror();
        };
        Mirror();
        detached.Show();
    }

    FrameworkElement ApplicationPill(Device target)
    {
        var state = target.Applications.Bar;
        var name = state.Title ?? T("application.context.picker");
        var title = Txt(name, 14, true);
        FrameworkElement icon = target.AppIcon is { } bitmap
            ? new Image { Source = bitmap, Width = 22, Height = 22, Stretch = Stretch.Uniform }
            : Icon(state.DisplayId == null ? "no-app" : "app", 22);
        var picker = new Button
        {
            Style = StyleOf("Flat"),
            Content = Line(icon, title.MarginOf(8, 0, 10, 0), Icon("chevron-down", 12, Muted)),
            Cursor = Cursors.Hand
        };
        picker.Height = 36;
        picker.Padding = new Thickness(10, 0, 10, 0);
        picker.ToolTip = state.DisplayId ?? T("application.context.picker_help");
        Name(picker, name);
        title.ToolTip = name;
        picker.Click += (_, _) =>
        {
            if (!CanUse || target != device || target.Applications.Bar != state) return;
            Drop(picker, AppMenu(target));
        };

        var parts = new List<UIElement> { picker };
        TextBlock? status = null;
        Button? action = null;
        if (state.Offer is { } offer)
        {
            parts.Add(Rule(true).Size(1, 16).Place(H.Center).MarginOf(3, 0, 9, 0));
            var text = T(offer.LabelKey);
            if (offer.HintName != null) text = text.Replace("%@", offer.HintName);
            else parts.Add(Icon(offer.Operation == "activate" ? "in-background" : "stop", 16, Muted).MarginOf(0, 0, 6, 0));
            status = Txt(text, 14, false, Muted);
            status.ToolTip = text;
            var key = offer.Operation == "select" ? "app_pill.switch" : "app_pill.open";
            action = Btn(Txt(T(key), 14, true, AccentText), () =>
            {
                if (!CanUse || target != device || target.Applications.Bar != state) return;
                Execute(target, "/v0/application-operations", new
                {
                    deviceId = target.Id, applicationId = offer.TargetId, operation = offer.Operation
                });
            }, T(key));
            action.Height = 36;
            if (offer.Operation == "select") action.ToolTip = T("application.context.foreground_hint");
            parts.Add(status);
            parts.Add(action);
        }

        var bar = ControlPill(parts.ToArray());
        bar.IsEnabled = CanUse;
        var fit = new Grid { Height = 44 };
        fit.Children.Add(bar);
        fit.SizeChanged += (_, e) =>
        {
            bool tight = e.NewSize.Width < 466;
            picker.Padding = new Thickness(tight ? 5 : 10, 0, tight ? 5 : 10, 0);
            title.FontSize = tight ? 13 : 14;
            title.MaxWidth = double.PositiveInfinity;
            if (status != null && action != null)
            {
                action.Padding = picker.Padding;
                status.FontSize = title.FontSize;
                status.MaxWidth = double.PositiveInfinity;
            }

            // Measure the complete pill with the active font, icon, and localized
            // button. Only the two captions may shrink when the row overflows.
            bar.Measure(new Size(double.PositiveInfinity, e.NewSize.Height));
            double excess = Math.Ceiling(bar.DesiredSize.Width - e.NewSize.Width);
            if (excess <= 0) return;
            double nameWidth = title.DesiredSize.Width - title.Margin.Left - title.Margin.Right;
            double hintWidth = status?.DesiredSize.Width ?? 0;
            double budget = Math.Max(0, nameWidth + hintWidth - excess);
            title.MaxWidth = Math.Min(nameWidth, Math.Max(budget - hintWidth, budget * .4));
            if (status != null) status.MaxWidth = budget - title.MaxWidth;
        };
        return fit;
    }

    void PickApp()
    {
        if (CanUse && device != null)
            Drop(Keyboard.FocusedElement as FrameworkElement ?? mirrorHost, AppMenu(device));
    }

    void InstallApplication(Device target)
    {
        if (!CanUse || target != device || selection == null || !target.Android) return;
        var token = selection.Token;
        var file = new Microsoft.Win32.OpenFileDialog { Title = T("apps.install"), Filter = "APK (*.apk)|*.apk" };
        if (file.ShowDialog(Window) != true || token.IsCancellationRequested || !CanUse || target != device) return;
        Execute(target, "/v0/application-operations", new { deviceId = target.Id, operation = "install", bundlePath = file.FileName });
    }

    ContextMenu AppMenu(Device target)
    {
        var state = target.Applications.Bar;
        var name = state.Title ?? T("application.context.picker");
        var menu = MenuOf();
        var feed = CancellationTokenSource.CreateLinkedTokenSource(selection?.Token ?? target.Token);
        var ct = feed.Token;
        menu.Closed += (_, _) => { feed.Cancel(); feed.Dispose(); };
        foreach (var app in target.Applications.Installed.Where(a => !a.Flag("system")))
        {
            var appId = app.Str("applicationId");
            var option = Option(app.Str("name"), null, () =>
            {
                if (!CanUse || target != device || state != target.Applications.Bar) return;
                Execute(target, "/v0/application-operations", new { deviceId = target.Id, applicationId = appId, operation = "select" });
            });
            option.ToolTip = appId;
            option.Icon = AppBadge(target, appId, 20, ct);
            option.Header = Pair(Txt(app.Str("name"), 14, appId == state.SelectedId).MarginOf(0, 2, 12, 2),
                appId == state.SelectedId ? Icon("check", 16, AccentText) : Box(null).Size(16, 16));
            option.MaxWidth = 364;
            Name(option, app.Str("name"));
            menu.Items.Add(option);
        }
        if (menu.Items.Count == 0) menu.Items.Add(new MenuItem { Header = T("empty.apps"), IsEnabled = false });
        if (target.Android)
        {
            menu.Items.Add(new Separator());
            menu.Items.Add(Option(T("apps.install"), "download", () => InstallApplication(target)));
        }
        if (state.SelectedId is { } id)
        {
            menu.Items.Add(new Separator());
            foreach (var operation in new[] { "relaunch", "terminate" })
            {
                if (operation == "terminate" && state.Presence == "not-running") continue;
                string prefix = "app_pill." + operation;
                menu.Items.Add(Option(T(prefix), operation == "relaunch" ? "restart" : "stop", () =>
                {
                    if (!CanUse || target != device || selection == null || target.Applications.Bar != state) return;
                    var token = selection.Token;
                    var confirm = ActionButton(prefix + ".confirm", () =>
                    {
                        Dismiss();
                        if (!token.IsCancellationRequested && CanUse && target.Applications.Bar.SelectedId == id)
                            Execute(target, "/v0/application-operations", new
                            {
                                deviceId = target.Id, applicationId = id,
                                operation = operation == "relaunch" ? "launch" : "terminate",
                                relaunch = operation == "relaunch"
                            });
                    }, true);
                    Dialog(T(prefix + ".title %@").Replace("%@", name), Txt(T(prefix + ".message")), confirm);
                }));
            }
        }
        return menu;
    }
}
