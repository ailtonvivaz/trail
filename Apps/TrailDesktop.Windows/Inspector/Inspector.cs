using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace TrailDesktop;

sealed partial class Shell
{
    static readonly (string Glyph, string Group, string[] Tools)[] Groups = [
        ("iphone","device",["info","applications","permissions","accessibility_settings"]),
        ("inspect","inspect",["accessibility_elements","screen_reader","app_data"]),
        ("simulate","simulate",["location","deep_links","camera","microphone"]),
        ("observe","observe",["logs","crashes","network","performance"])
    ];
    int group { get => device!.InspectorGroup; set => device!.InspectorGroup = value; }
    int[] tabs => device!.InspectorTabs;
    TabControl? toolStrip;
    static string ToolGlyph(string key) => key switch
    {
        "applications" => "apps",
        "accessibility_settings" => "text-size",
        "accessibility_elements" => "elements",
        _ => key.Replace('_', '-')
    };
    string TabTitle(string key) => key == "screen_reader"
        ? T(device!.Android ? "screen_reader.name.talkback" : "screen_reader.name.voiceover")
        : T("inspector." + key);
    Grid? drawerTools;
    void ChooseGroup(int g)
    {
        if (drawerTools != null)
        {
            if (group == g) Dismiss();
            else { group = g; Inspector(); }
            return;
        }
        if (OverlayTools) { group = g; ShowTools(); return; }
        showInspector = group != g || !showInspector;
        group = g;
        toolsWidth.Width = new GridLength(InspectorOpen ? 452 : 49);
        Mirror(); Inspector();
    }
    void Inspector()
    {
        CloseInspector();
        var host = drawerTools ?? inspector;
        host.Children.Clear();
        toolStrip = null;
        bool openPanel = drawerTools != null || InspectorOpen;
        var rail = Stack().MarginOf(4, 8, 4);
        for (int i = 0; i < Groups.Length; i++)
        {
            int g = i;
            var title = T("inspector.group." + Groups[g].Group);
            var b = Tool(Groups[g].Glyph, title, () => ChooseGroup(g)).Size(40, 36);
            if (openPanel && i == group) b.Fill(Hover);
            var slot = Layers(b).MarginOf(0, 0, 0, 4);
            if (openPanel && i == group) { var p = Pill(true).Place(H.Right); p.IsHitTestVisible = false; slot.Children.Add(p); }
            rail.Children.Add(slot);
        }
        var layout = new DockPanel();
        DockPanel.SetDock(rail, Dock.Right); layout.Children.Add(rail);
        var edge = Rule(true); DockPanel.SetDock(edge, Dock.Right); layout.Children.Add(edge);
        host.Children.Add(layout);
        if (!openPanel) { layout.LastChildFill = false; return; }
        layout.Children.Add(Rule(true));
        var strip = new TabControl { Style = StyleOf("InspectorTabs") };
        toolStrip = strip;
        Name(strip, T("inspector.tools"));
        var tools = Groups[group].Tools;
        foreach (var key in tools)
        {
            var title = TabTitle(key);
            var tab = new TabItem
            {
                Header = Icon(ToolGlyph(key), 18),
                ToolTip = title,
                Style = StyleOf("InspectorTab"),
                Cursor = Cursors.Hand
            };
            Name(tab, title);
            ToolTipService.SetShowsToolTipOnKeyboardFocus(tab, true);
            ToolTipService.SetPlacement(tab, System.Windows.Controls.Primitives.PlacementMode.Bottom);
            strip.Items.Add(tab);
        }
        strip.SelectedIndex = tabs[group];
        void ShowTool()
        {
            if (strip.SelectedItem is not TabItem selected || strip != toolStrip) return;
            CloseInspector();
            tabs[group] = strip.SelectedIndex;
            selected.Content = ToolContent(tools[strip.SelectedIndex]);
        }
        strip.SelectionChanged += (_, e) =>
        {
            if (e.OriginalSource != strip) return;
            foreach (TabItem former in e.RemovedItems) former.Content = null;
            ShowTool();
        };
        strip.PreviewKeyDown += (_, e) =>
        {
            if (e.OriginalSource is not TabItem || Keyboard.Modifiers != ModifierKeys.None) return;
            var next = e.Key switch
            {
                Key.Left => (strip.SelectedIndex + tools.Length - 1) % tools.Length,
                Key.Right => (strip.SelectedIndex + 1) % tools.Length,
                Key.Home => 0,
                Key.End => tools.Length - 1,
                _ => -1
            };
            if (next < 0) return;
            e.Handled = true;
            strip.SelectedIndex = next;
            ((TabItem)strip.SelectedItem).Focus();
        };
        ShowTool();
        layout.Children.Add(strip);
    }

    static TextBlock ToolNote(string value)
    {
        var p = Txt(value, 14, false, Muted); p.TextWrapping = TextWrapping.Wrap; return p;
    }
    static Border Card(params UIElement[] rows)
    {
        var panel = Stack();
        foreach (var row in rows)
        {
            if (panel.Children.Count > 0) panel.Children.Add(Rule());
            panel.Children.Add(row);
        }
        return Box(panel, CardFill, 5, Edge);
    }
    static FrameworkElement Row(UIElement label, UIElement right)
    {
        var row = Pair(label, right);
        row.MinHeight = 43; row.MarginOf(15, 0, 9, 0); return row;
    }
    static FrameworkElement Row(string label, UIElement right)
    {
        var caption = Txt(label); caption.TextWrapping = TextWrapping.Wrap;
        return Row(caption.MarginOf(0, 4, 5, 4), right);
    }
    internal static string? DeviceTime(JsonElement settings)
    {
        var zone = settings.Str("effectiveTimeZone");
        if (settings.Field("deviceTime").Timestamp() is not { } instant ||
            !TimeZoneInfo.TryFindSystemTimeZoneById(zone, out var deviceZone)) return null;
        return TimeZoneInfo.ConvertTime(instant, deviceZone).ToString("t", LanguageCulture);
    }

    static FrameworkElement Value(string label, string value) => Row(label, Txt(value, 14, false, Muted).MarginOf(0, 0, 5));
    FrameworkElement CopyRow(string label, string value, string help, bool secondary = false)
    {
        var text = Txt(value, 14, false, secondary ? Muted : Ink);
        text.FontFamily = new FontFamily("Cascadia Mono, Consolas");
        return Row(label, Line(text, Btn(Icon("copy", 16, Muted), () => Copy(value), help).MarginOf(7)));
    }

    ToolPage? activeTool;

    void CloseInspector()
    {
        activeTool?.Dispose();
        activeTool = null;
    }

    FrameworkElement ToolContent(string key)
    {
        var target = device!;
        var page = new ToolPage(this, target);
        activeTool = page;
        if (key == "info") page.AboutDevice();
        if (target.Occupied)
        {
            if (key != "info") page.Hint("inspector.take_over");
            return page.View;
        }
        if (!target.On || !target.Available)
        {
            if (key != "info") page.Hint(target.Available ? "device.off" : "offline");
            return page.View;
        }
        if (string.IsNullOrEmpty(target.AppId) &&
            key is "permissions" or "app_data" or "performance" or "deep_links")
        {
            page.RequireApp();
            return page.View;
        }
        switch (key)
        {
            case "info": page.Settings(); break;
            case "applications": page.Applications(); break;
            case "permissions": page.Permissions(); break;
            case "accessibility_settings": page.Accessibility(); break;
            case "accessibility_elements": page.Elements(); break;
            case "screen_reader": page.Reader(TabTitle(key)); break;
            case "app_data": page.AppData(); break;
            case "location": page.Location(); break;
            case "deep_links": page.Links(); break;
            case "camera": page.Camera(); break;
            case "microphone": page.Microphone(); break;
            case "logs": page.Logs(); break;
            case "crashes": page.Crashes(); break;
            case "network": page.Network(); break;
            case "performance": page.Performance(); break;
        }
        return page.View;
    }

    sealed partial class ToolPage : IDisposable
    {
        readonly Shell shell;
        readonly Device target;
        readonly CancellationTokenSource life;
        readonly CancellationToken token;
        readonly StackPanel form = Stack().MarginOf(16, 0, 16, 18);
        readonly string deviceId;
        readonly string applicationId;
        readonly string appName;
        readonly TextBlock status = ToolNote("");
        readonly HashSet<string> unavailable = [];
        bool busy;

        internal ToolPage(Shell shell, Device target)
        {
            this.shell = shell;
            this.target = target;
            deviceId = target.Id;
            applicationId = target.AppId ?? "";
            appName = target.AppName ?? applicationId;
            life = CancellationTokenSource.CreateLinkedTokenSource(target.Token);
            token = life.Token;
            View = Above(status.MarginOf(16, 5, 16), Scroll(form));
            status.Visibility = Visibility.Collapsed;
        }

        internal FrameworkElement View { get; }
        bool CanChange => shell.CanUse && target == shell.device && !token.IsCancellationRequested;
        public void Dispose()
        {
            life.Cancel();
            tableLife?.Dispose();
            detailLife?.Dispose();
            life.Dispose();
            shell.HighlightElement(default);
        }

        void Message(string text)
        {
            status.Text = text;
            status.Visibility = text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        }

        static string Display(JsonElement data, string key)
            => data.Field(key).ValueKind is JsonValueKind.Undefined or JsonValueKind.Null
                ? "" : data.Field(key).ToString();

        static string[] Values(JsonElement data, string key)
            => data.Items(key).Select(x => x.ToString()).ToArray();

        public void Hint(string key)
            => form.Children.Add(ToolNote(T(key)).MarginOf(0, 20));

        public void RequireApp()
            => form.Children.Add(ActionButton("application.context.picker", shell.PickApp).MarginOf(0, 16));

        static void Section(StackPanel panel, string heading, params UIElement[] rows)
        {
            panel.Children.Clear();
            panel.Children.Add(Txt(heading, 14, true).MarginOf(0, 16, 0, 7));
            if (rows.Length > 0) panel.Children.Add(Card(rows));
            else panel.Children.Add(ToolNote(T("tools.no_data")));
        }

        StackPanel Slot()
        {
            var node = Stack();
            form.Children.Add(node);
            return node;
        }

        // The tab owns its subscriptions, request cancellation and highlights.
        async Task Run(Func<Task> operation, CancellationToken ct, string? route = null)
        {
            try
            {
                await operation();
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
            catch (Exception error)
            {
                if (ct.IsCancellationRequested) return;
                Message(route == "locations/clear" && error is TrailException { Code: "capability_unavailable" }
                    ? T("tools.restore_location.unavailable") : ErrorText(error));
            }
        }

        async Task Post(string route, object payload, Action<JsonElement>? done = null, bool confirm = false)
        {
            if (busy || token.IsCancellationRequested) return;
            if (!CanChange)
            {
                Message(T("tools.read_only"));
                return;
            }
            busy = true;
            form.IsEnabled = false;
            Message(T("tools.pending"));
            try
            {
                await Run(async () =>
                {
                    var reply = await target.Api.PostAsync("/v0/" + route, payload, token, confirm);
                    token.ThrowIfCancellationRequested();
                    Message("");
                    done?.Invoke(reply);
                }, token, route);
            }
            finally
            {
                busy = false;
                form.IsEnabled = true;
            }
        }

        Button Send(string key, string route, Func<object> payload, Action<JsonElement>? done = null)
        {
            var button = ActionButton(key, () => _ = Post(route, payload(), done));
            button.IsEnabled = CanChange;
            return button;
        }

        // Keep the proposed value visible while the request is pending. A rejected
        // change restores the last reading, even when the topic never emits again.
        ComboBox Selection(string label, IEnumerable<string> options, int selected,
            string route, Func<int, object> request)
        {
            ComboBox? box = null;
            bool restoring = false;
            async void Changed(int index)
            {
                if (restoring || box == null || index == selected) return;
                bool accepted = false;
                await Post(route, request(index), _ => accepted = true);
                if (accepted || token.IsCancellationRequested) return;
                restoring = true;
                box.SelectedIndex = selected;
                restoring = false;
            }
            box = Choose(label, options, selected, Changed);
            box.IsEnabled = CanChange;
            return box;
        }

        CheckBox Toggle(string label, bool current, string route, Func<bool, object> request)
        {
            CheckBox? box = null;
            async void Changed(bool next)
            {
                if (box == null) return;
                bool accepted = false;
                await Post(route, request(next), _ => accepted = true);
                if (!accepted && !token.IsCancellationRequested) box.IsChecked = current;
            }
            box = Switch(label, current, Changed);
            box.IsEnabled = CanChange;
            return box;
        }

        void Watch(string topic, Action<JsonElement> render, object? parameters = null,
                   bool global = false, CancellationToken? stop = null)
        {
            var ct = stop ?? token;
            var subscription = new Dictionary<string, object> { ["topic"] = topic };
            if (!global) subscription["deviceId"] = deviceId;
            if (parameters != null) subscription["params"] = parameters;

            void Receive(JsonElement message)
            {
                if (ct.IsCancellationRequested) return;
                var value = message.Field("value");
                if (value.ValueKind == JsonValueKind.Undefined) return;
                if (value.Str("state") == "unavailable")
                {
                    unavailable.Add(topic);
                    Message(ErrorText(value.Failure()));
                    return;
                }
                if (unavailable.Remove(topic) && unavailable.Count == 0) Message("");
                render(value.Str("state") == "available" || value.Flag("available") ? value.Field("data") : value);
            }
            _ = Run(() => target.Api.ObserveAsync([subscription], Receive, ct), ct);
        }

        void Read(string route, object payload, Action<JsonElement> render)
        {
            _ = Run(async () =>
            {
                var data = await target.Api.PostAsync("/v0/" + route, payload, token);
                if (!token.IsCancellationRequested) render(data);
            }, token);
        }

        public void AboutDevice()
        {
            var rows = new List<UIElement>();
            if (!string.IsNullOrEmpty(target.Serial))
                rows.Add(shell.CopyRow(T("info.serial"), target.Serial, T("device.copy_serial")));
            if (!string.IsNullOrEmpty(target.Reference))
                rows.Add(shell.CopyRow(T("info.trail_reference"), target.Reference, T("info.copy_reference"), true));
            var state = T(target.Occupied ? "device.display_state.in_use_by_other_trail" : !target.Available ? "offline" : target.On ? "device.state.started" : "device.state.stopped");
            var dot = Box(null, target.Occupied ? "OtherTrailBrush" : target.On ? Success : Muted, 5).Size(8, 8);
            rows.Add(Row(T("info.state"), Line(dot, Txt(state).MarginOf(8))));
            if (!string.IsNullOrEmpty(target.Model)) rows.Add(Value(T("info.model"), target.Model));
            rows.Add(Value(T("info.system"), target.OS));
            Section(Slot(), T("info.device"), rows.ToArray());
        }

        public void Settings()
        {
            var sound = Slot();
            Watch("soundOutput", data =>
            {
                if (!data.Flag("showsControl")) { sound.Children.Clear(); return; }
                var outputs = data.Items("outputs").ToArray();
                var ids = new[] { "system", "none" }.Concat(outputs.Select(o => o.Str("id"))).ToArray();
                var labels = new[] { T("system"), T("sound.output.none") }.Concat(outputs.Select(o => o.Str("name")));
                var output = Selection(T("sound.output"), labels, Array.IndexOf(ids, data.Flag("muted") ? "none" : data.Str("output")),
                    "device-sound-output-changes", i => new { deviceId, output = ids[i] });
                var mute = Toggle(T("sound.mute_for_agents"), data.Flag("muteForAgents"),
                    "device-sound-output-changes", value => new { deviceId, muteForAgents = value });
                output.IsEnabled = mute.IsEnabled = CanChange && string.IsNullOrEmpty(data.Str("unsupportedReason"));
                Section(sound, T("sound.section"), Row(T("sound.output"), output), Row(T("sound.mute_for_agents"), mute));
            });
            var language = Slot();
            var clock = Slot();
            Watch("regional", data =>
            {
                var settings = data.Field("settings");
                var capabilities = settings.Field("capabilities");
                var supported = capabilities.Field("supported");
                var readOnly = Values(capabilities, "readOnlyFields");
                var languages = Values(settings, "languages");
                var zones = Values(supported, "timeZones");
                var languageCodes = Values(supported, "languages");
                var firstLanguage = languages.FirstOrDefault() ?? "";
                var effectiveZone = settings.Str("effectiveTimeZone");
                UIElement Setting(string key, string field, string[] options, string current,
                    Func<string, object> change)
                {
                    if (!CanChange || readOnly.Contains(field) || options.Length == 0)
                        return Value(T(key), current);
                    var values = options.Prepend(current).Distinct().ToArray();
                    var select = Selection(T(key), values, 0, "regional-setting-changes",
                        index => new { deviceId, changes = change(values[index]) });
                    return Row(T(key), select);
                }
                Section(language, T("info.regional.language_region"),
                    Setting("info.regional.language", "languages", languageCodes, firstLanguage,
                        value => new { languages = languages.Prepend(value).Distinct().ToArray() }));
                Section(clock, T("info.regional.date_time"),
                    effectiveZone.Length == 0
                        ? Value(T("info.regional.time_zone"), T("tools.unknown"))
                        : Setting("info.regional.time_zone", "timeZone", zones, effectiveZone,
                            value => new { timeZone = new { identifier = value } }),
                    Value(T("info.regional.time"), DeviceTime(settings) ?? T("tools.unknown")));
            });
        }

        public void Applications()
        {
            var query = new TextBox { Height = 32, VerticalContentAlignment = V.Center };
            Name(query, T("search"));
            var hint = Txt(T("search"), 14, false, Muted).MarginOf(10);
            hint.IsHitTestVisible = false;
            var system = Tool("filter", T("apps.show_system"), () => { });
            bool showSystem = false;
            var panels = Stack();
            var apps = Array.Empty<JsonElement>();
            var filter = Pair(Layers(query, hint), system.MarginOf(6));
            var install = Tool("add", T("apps.install"), () => shell.InstallApplication(target));
            install.IsEnabled = CanChange;
            install.Visibility = target.Android ? Visibility.Visible : Visibility.Collapsed;
            form.Children.Add(Pair(Txt(T("apps.installed"), 14, true), install).MarginOf(0, 9, 0, 5));
            form.Children.Add(panels);
            var view = (DockPanel)View;
            DockPanel.SetDock(filter, Dock.Bottom);
            view.Children.Insert(1, filter.MarginOf(16, 8, 16, 12));
            FrameworkElement ApplicationRow(JsonElement app)
            {
                var id = app.Str("applicationId");
                var title = app.Str("name");
                var version = app.Str("version");
                var selected = target.Applications.Bar.SelectedId == id;
                var running = selected && target.Applications.Bar.Presence is "foreground" or "covered" or "background";
                var launch = Send("apps.open", "application-operations",
                    () => new { deviceId, applicationId = id, operation = "launch" });
                launch.Padding = new Thickness(11, 4, 11, 4);
                var heading = Pair(Txt(title, 14, true), Txt(version, 12, false, Muted).MarginOf(6));
                var details = Stack(heading, Txt(id, 12, false, Muted).MarginOf(0, 2));
                if (selected)
                {
                    var dot = Box(null, running ? Success : Accent, 4).Size(7, 7).Place(H.Center);
                    details.Children.Add(Line(dot, Txt(T(running ? "apps.running" : "apps.active"), 12, false, Muted)
                        .MarginOf(6)).MarginOf(0, 3));
                }
                var badge = AppBadge(target, id, 32, token).Place(H.Center).MarginOf(0, 0, 11);
                var label = new DockPanel();
                label.Children.Add(badge);
                label.Children.Add(details);
                var choose = Btn(label,
                    () => _ = Post("application-operations", new { deviceId, applicationId = id, operation = "select" }),
                    title + " · " + id);
                choose.IsEnabled = CanChange;
                choose.HorizontalContentAlignment = H.Stretch;
                choose.Padding = new Thickness(10, 9, 9, 9);
                var row = Pair(choose, launch.MarginOf(4, 0, 10));
                if (!selected) return row;
                var mark = Pill(true);
                mark.IsHitTestVisible = false;
                return Layers(row, mark);
            }
            void Filter()
            {
                panels.Children.Clear();
                var phrase = query.Text.Trim();
                hint.Visibility = query.Text.Length > 0 ? Visibility.Collapsed : Visibility.Visible;
                var matches = apps.Where(a => a.Str("name").Contains(phrase, StringComparison.CurrentCultureIgnoreCase)
                    || a.Str("applicationId").Contains(phrase, StringComparison.OrdinalIgnoreCase));
                foreach (var group in matches.Where(a => showSystem || !a.Flag("system")).GroupBy(a => a.Flag("system")))
                {
                    if (group.Key) panels.Children.Add(Txt(T("apps.system"), 14, true).MarginOf(0, 16, 0, 8));
                    panels.Children.Add(Card(group.Select(ApplicationRow).ToArray()));
                }
                if (panels.Children.Count == 0) panels.Children.Add(ToolNote(T("empty.apps")).MarginOf(0, 16));
            }
            system.Click += (_, _) => Drop(system, MenuOf(Option(T("apps.show_system"), null, () =>
            {
                showSystem = !showSystem;
                if (showSystem) system.Fill(Hover);
                else system.ClearValue(Control.BackgroundProperty);
                Filter();
            }, showSystem)));
            query.TextChanged += (_, _) => Filter();
            target.Applications.PresenceChanged += Filter;
            token.Register(() => target.Applications.PresenceChanged -= Filter);
            Watch("applications", data =>
            {
                apps = data.Items("applications").OrderBy(a => a.Flag("system"))
                    .ThenBy(a => a.Str("name"), StringComparer.CurrentCultureIgnoreCase).ToArray();
                Filter();
            });
        }

        public void Permissions()
        {
            var permissions = Slot();
            Watch("permissions", data =>
            {
                var rows = new List<UIElement>();
                foreach (var item in data.Items("permissions"))
                {
                    var status = item.Str("status");
                    var choices = Values(item, "settableStatuses").Prepend(status).Distinct().ToArray();
                    var label = PermissionName(item.Str("kind"));
                    if (choices.Length <= 1)
                    {
                        rows.Add(Value(label, PermissionLabel(status)));
                        continue;
                    }
                    var selector = Selection(label, choices.Select(PermissionLabel), 0, "app-permissions/set",
                        i => new { deviceId, bundleId = applicationId, kind = item.Str("kind"), status = choices[i] });
                    rows.Add(Row(label, selector));
                }
                Section(permissions, appName, rows.ToArray());
            }, new { applicationId });
        }

        string PermissionName(string kind) => T(kind switch
        {
            "faceid" => "permissions.kind.face_id",
            "speech-recognition" => "permissions.kind.speech_recognition",
            "local-network" => "permissions.kind.local_network",
            "nearby-devices" => "permissions.kind.nearby_devices",
            "media-library" when target.Android => "permissions.kind.android_media",
            "motion" when target.Android => "permissions.kind.android_motion",
            "media-library" => "permissions.kind.media_library",
            "camera" or "location" or "microphone" or "photos" or "contacts" or "calendar" or "reminders" or
                "motion" or "siri" or "notifications" or "tracking" or "bluetooth" or "health" or "phone" or
                "sms" or "storage" or "sensors" => "permissions.kind." + kind,
            _ => "permissions.kind.unknown"
        });

        static string PermissionLabel(string status) => T(status switch
        {
            "not_determined" => "tools.permission.ask",
            "denied" => "tools.permission.denied",
            "granted" => "tools.permission.allowed",
            "granted_while_using" => "tools.permission.using",
            "granted_always" => "tools.permission.always",
            "granted_limited" => "tools.permission.limited",
            "granted_approximate" => "tools.permission.approximate",
            "mixed" => "tools.permission.mixed",
            _ => "tools.unknown"
        });

        public void Accessibility()
        {
            var panel = Slot();
            JsonElement baseline = default;
            var restore = ActionButton("accessibility.restore", () => { }).Place(H.Left).MarginOf(0, 16);
            restore.IsEnabled = false;
            restore.Click += (_, _) =>
            {
                if (baseline.ValueKind == JsonValueKind.Array)
                    _ = Post("accessibility-settings-restores", new { deviceId, settings = baseline }, Render, confirm: true);
            };
            form.Children.Add(restore);
            async Task<string?> Set(string key, string value)
            {
                string? result = null;
                await Post("accessibility-setting-mutations", new { deviceId, key, value }, reply =>
                {
                    var current = reply.Field("current").Str("value");
                    if (current.Length > 0) result = current;
                }, confirm: true);
                return result;
            }
            Watch("accessibilitySettings", Render);
            void Render(JsonElement data)
            {
                panel.Children.Clear();
                var catalog = data.Items("catalog").ToDictionary(d => d.Str("key"));
                var settings = data.Items("settings").ToDictionary(d => d.Str("key"));
                if (baseline.ValueKind == JsonValueKind.Undefined && settings.Count > 0 && settings.Count == catalog.Count)
                    baseline = data.Field("settings").Clone();
                restore.IsEnabled = CanChange && baseline.ValueKind == JsonValueKind.Array &&
                    settings.Count == baseline.GetArrayLength() && !JsonElement.DeepEquals(baseline, data.Field("settings"));
                void Group(string? heading, params string[] keys)
                {
                    var rows = new List<UIElement>();
                    foreach (var key in keys)
                    {
                        if (!catalog.TryGetValue(key, out var descriptor) || !settings.TryGetValue(key, out var state)) continue;
                        var label = SettingName(key);
                        var values = Values(descriptor, "acceptedValues");
                        var current = state.Str("value");
                        var index = Array.IndexOf(values, current);
                        if (!state.Flag("supported") || index < 0 || values.Length < 2)
                        {
                            rows.Add(Value(label, index < 0 || !state.Flag("supported") ? T("unsupported") : SettingValue(current)));
                            continue;
                        }
                        if (key is "text-size" or "display-size")
                        {
                            rows.Add(ScaleRow(label, values, index, v => Set(key, v)));
                            continue;
                        }
                        if (values.Length == 2 && values.Contains("on") && values.Contains("off"))
                        {
                            var toggle = Switch(label, current == "on", _ => { });
                            toggle.IsEnabled = CanChange;
                            toggle.Click += async (_, _) =>
                            {
                                current = await Set(key, toggle.IsChecked == true ? "on" : "off") ?? current;
                                toggle.IsChecked = current == "on";
                            };
                            rows.Add(Row(label, toggle));
                            continue;
                        }
                        var choice = Choose(label, values.Select(SettingValue), index, _ => { });
                        choice.IsEnabled = CanChange;
                        bool restoring = false;
                        choice.SelectionChanged += async (_, _) =>
                        {
                            if (restoring || choice.SelectedIndex < 0) return;
                            current = await Set(key, values[choice.SelectedIndex]) ?? current;
                            restoring = true;
                            choice.SelectedIndex = Array.IndexOf(values, current);
                            restoring = false;
                        };
                        rows.Add(Row(label, choice));
                    }
                    if (rows.Count == 0) return;
                    if (heading != null) panel.Children.Add(Txt(T(heading), 14, true).MarginOf(0, 18, 0, 7));
                    panel.Children.Add(Card(rows.ToArray()).MarginOf(0, heading == null ? 16 : 0));
                }
                Group(null, "appearance");
                Group("accessibility.display", "text-size", "display-size", "bold-text");
                Group("accessibility.vision", "increase-contrast", "reduce-transparency", "button-shapes", "invert-colors", "color-filter");
                Group("accessibility.motion", "reduce-motion");
                if (panel.Children.Count == 0) panel.Children.Add(ToolNote(T("tools.no_data")));
            }
        }

        FrameworkElement ScaleRow(string label, string[] values, int active, Func<string, Task<string?>> set)
        {
            var slider = new Slider
            {
                Maximum = values.Length - 1, TickFrequency = 1, IsSnapToTickEnabled = true,
                SmallChange = 1, LargeChange = 1, IsMoveToPointEnabled = true,
                Value = active, IsEnabled = CanChange, VerticalAlignment = V.Center
            };
            var reading = Txt(values[active], 14, false, Muted);
            Name(slider, label);
            async void Apply()
            {
                var next = (int)Math.Round(slider.Value);
                if (active == next || !slider.IsLoaded || busy) return;
                var result = await set(values[next]);
                var index = result == null ? -1 : Array.IndexOf(values, result);
                if (index >= 0) active = index;
                slider.Value = active;
            }
            slider.ValueChanged += (_, _) =>
            {
                reading.Text = values[(int)Math.Round(slider.Value)];
                AutomationProperties.SetHelpText(slider, reading.Text);
                if (!slider.IsMouseCaptureWithin && Mouse.LeftButton != MouseButtonState.Pressed) Apply();
            };
            slider.LostMouseCapture += (_, _) => Apply();
            slider.PreviewMouseLeftButtonUp += (_, _) => Apply();
            return Stack(Pair(Txt(label), reading), slider.MarginOf(0, 4)).MarginOf(15, 10, 14, 8);
        }

        static string SettingValue(string value) => value switch
        {
            "on" or "off" or "none" or "light" or "dark" or "grayscale" or "protanopia" or
                "deuteranopia" or "tritanopia" => T("value." + value),
            _ => value
        };

        static string SettingName(string key) => key switch
        {
            "appearance" or "text-size" or "display-size" or "bold-text" or "increase-contrast" or "reduce-motion" or
                "reduce-transparency" or "button-shapes" or "invert-colors" or "color-filter" =>
                T("accessibility.setting." + key.Replace('-', '_')),
            _ => T("tools.unknown")
        };
    }
}
