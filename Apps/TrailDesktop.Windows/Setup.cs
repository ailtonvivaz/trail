namespace TrailDesktop;

internal sealed class NewDeviceForm
{
    string system = "", model = "", modelName = "";
    bool customName;
    internal string Name { get; private set; } = "";

    internal static bool CanChooseModel(JsonElement entry) =>
        entry.Str("status") == "ready" ||
        (entry.Str("status") == "needs_action" && entry.Str("reason") == "device_missing" &&
         entry.Items("plan").All(step => step.Str("kind") == "create_device" &&
             step.Field("blockedBy").ValueKind != JsonValueKind.Object));

    internal int SystemIndex(JsonElement[] systems)
    {
        int selected = Array.FindIndex(systems, s => s.Str("version") == system);
        return selected >= 0 ? selected : Math.Max(0, Array.FindIndex(systems, s => s.Flag("installed")));
    }

    internal (JsonElement[] Models, int Index) SelectSystem(JsonElement selected, JsonElement[] models)
    {
        system = selected.Str("version");
        var allowed = selected.Items("modelIds").Select(id => id.GetString()).ToHashSet();
        var compatible = models.Where(m => allowed.Contains(m.Str("id"))).ToArray();
        if (compatible.Length == 0) compatible = models;
        int index = Math.Max(0, Array.FindIndex(compatible, m => m.Str("id") == model));
        SelectModel(compatible[index]);
        return (compatible, index);
    }

    internal void SelectModel(JsonElement selected)
    {
        model = selected.Str("id");
        modelName = selected.Str("name");
        if (!customName) Name = modelName;
    }

    internal void WriteName(string value)
    {
        if (Name == value) return;
        Name = value;
        customName = !string.IsNullOrWhiteSpace(value) && value != modelName;
    }
}

sealed partial class Shell
{
    void NewDevice()
    {
        var panel = Stack();
        var submit = ActionButton("new_device.create", () => { }, true);
        submit.IsEnabled = false;
        SetupPage(panel, submit);
        Dialog(T("sidebar.add_device"), panel, submit, 466);
    }

    void SetupPage(StackPanel body, Button? create = null)
    {
        if (client == null)
        {
            body.Children.Add(Txt(connectionIssue ?? T("connection.wait")).MarginOf(0, 12));
            if (!connecting) body.Children.Add(ActionButton("retry", () => { Dismiss(); Connect(); }).Place(H.Left));
            return;
        }
        var state = Stack();
        var feed = CancellationTokenSource.CreateLinkedTokenSource(Lifetime);
        state.Unloaded += (_, _) => { feed.Cancel(); feed.Dispose(); };
        body.Children.Add(state);
        _ = SetupFeedAsync(client, state, feed.Token, create);
    }

    async Task SetupFeedAsync(TrailClient api, StackPanel panel, CancellationToken ct, Button? create)
    {
        try
        {
            var form = new NewDeviceForm();
            if (create != null) create.Click += (_, _) => (create.Tag as Action)?.Invoke();
            panel.Children.Add(new ProgressBar { IsIndeterminate = true });
            await api.ObserveAsync([new { topic = "platformSetup" }], message =>
            {
                var snapshot = message.Field("value");
                if (ct.IsCancellationRequested || snapshot.ValueKind != JsonValueKind.Object) return;
                if (create != null) { create.Tag = null; create.IsEnabled = false; }
                panel.Children.Clear();
                foreach (var item in snapshot.Items("platforms").Where(p => p.Str("platform") == "android"))
                    DrawAndroid(api, panel, item, ct, create, form);
                if (panel.Children.Count == 0) panel.Children.Add(Txt(T("unsupported")));
            }, ct);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (Exception ex)
        {
            if (ct.IsCancellationRequested) return;
            panel.Children.Clear();
            if (create != null) { create.Tag = null; create.IsEnabled = false; }
            panel.Children.Add(Txt(ErrorText(ex)));
        }
    }

    void DrawAndroid(TrailClient api, StackPanel panel, JsonElement entry, CancellationToken ct, Button? create, NewDeviceForm form)
    {
        bool ready = entry.Str("status") == "ready";
        bool selectable = NewDeviceForm.CanChooseModel(entry);
        if (create == null)
        {
            var heading = Txt(T(ready ? "settings.platforms.status.ready" :
                selectable ? "setup.device_missing" : "settings.platforms.status.not_configured"), 13, false,
                ready ? Success : Muted);
            panel.Children.Add(Pair(Line(Icon("android-phone"), Txt(T("settings.platforms.android"), 16, true).MarginOf(10)), heading));
            var tools = entry.Field("toolchain");
            if (tools.Str("name") != "")
                panel.Children.Add(Txt((tools.Str("name") + " " + tools.Str("version")).Trim(), 13, false, Muted).MarginOf(0, 10));
            var system = entry.Field("system");
            if (system.Str("name").Length > 0) panel.Children.Add(Txt(system.Str("name") + " " + system.Str("version")));
            panel.Children.Add(Rule().MarginOf(0, 14, 0, 14));
        }

        var job = entry.Field("job");
        var phase = job.Str("phase");
        if (phase.Length != 0 && job.Str("outcome") == "")
        {
            var progress = new ProgressBar { Height = 6, IsIndeterminate = true };
            if (job.Field("bytesDone").ValueKind == JsonValueKind.Number &&
                job.Field("bytesTotal").ValueKind == JsonValueKind.Number && job.Field("bytesTotal").GetInt64() > 0)
            {
                progress.IsIndeterminate = false;
                progress.Maximum = job.Field("bytesTotal").GetInt64();
                progress.Value = job.Field("bytesDone").GetInt64();
            }
            var cancel = ActionButton("action.cancel", () => _ = SetupActionAsync(api,
                "/v0/platform-setup-cancellations", new { platform = "android" }, ct));
            cancel.Visibility = SidebarSetup.Cancellable(phase) ? Visibility.Visible : Visibility.Collapsed;
            panel.Children.Add(Pair(Txt(LabelOrDefault("setup.phase." + phase, "tools.pending")), cancel));
            panel.Children.Add(progress.MarginOf(0, 14));
            return;
        }
        if (job.Str("outcome") == "failed") panel.Children.Add(Txt(T("setup.failed"), 14, true, Critical));
        if (entry.Str("status") is "checking" or "unsupported")
        {
            panel.Children.Add(Txt(T(entry.Str("status") == "checking" ? "connection.wait" : "unsupported")));
            return;
        }

        if (create != null && !selectable)
        {
            panel.Children.Add(Txt(T("settings.platforms.status.not_configured"), 14));
            panel.Children.Add(ActionButton("settings.tab.platforms", () => SettingsPage(1)).Place(H.Left).MarginOf(0, 14));
            return;
        }
        var steps = selectable && create != null ? [] : entry.Items("plan").ToArray();
        foreach (var step in steps)
        {
            var description = Line(Icon("chevron-right", 14), Txt(LabelOrDefault("setup.step." + step.Str("kind"), "unsupported")).MarginOf(8));
            var size = step.Field("downloadBytes");
            panel.Children.Add(Pair(description, Txt(size.ValueKind == JsonValueKind.Number ?
                (size.GetDouble() / (1024 * 1024)).ToString("N0") + " MiB" : "", 13, false, Muted)).MarginOf(0, 6));
            if (step.Field("blockedBy").ValueKind == JsonValueKind.Object)
            {
                panel.Children.Add(Txt(T("setup.blocked"), 13, false, Critical));
                return;
            }
        }

        var catalog = entry.Field("catalog");
        var systems = catalog.Items("systems").Where(s => s.Str("unsupportedReason") == "").ToArray();
        var models = catalog.Items("models").ToArray();
        var custom = selectable && systems.Length > 0 && models.Length > 0;
        if (!custom && (ready || create != null)) { if (create != null) panel.Children.Add(Txt(T("unsupported"))); return; }
        if (custom && create == null)
        {
            panel.Children.Add(ActionButton("sidebar.add_device", NewDevice).Place(H.Right));
            return;
        }
        ComboBox? version = null, model = null;
        JsonElement[] supported = [];
        var label = new TextBox { MaxLength = 64, Height = 32, VerticalAlignment = V.Center, VerticalContentAlignment = V.Center };
        if (custom)
        {
            panel.Children.Add(Line(Icon("android-phone", 20, AccentText),
                Txt(T("settings.platforms.android"), 15, true).MarginOf(9)).MarginOf(0, 2, 0, 12));
            Name(label, T("new_device.field.name"));
            void SelectModel(int index)
            {
                form.SelectModel(supported[index]);
                label.Text = form.Name;
            }
            void Models(int index)
            {
                var choice = form.SelectSystem(systems[index], models);
                supported = choice.Models;
                model!.ItemsSource = supported.Select(m => m.Str("name")).ToArray();
                model.SelectedIndex = choice.Index;
                label.Text = form.Name;
            }
            model = Choose(T("info.model"), [], -1, SelectModel);
            version = Choose(T("info.system"), systems.Select(s => s.Str("version")), form.SystemIndex(systems), Models);
            Models(version.SelectedIndex);
            label.TextChanged += (_, _) => form.WriteName(label.Text);
            model.Width = version.Width = label.Width = 238;
            panel.Children.Add(Card(Row(T("info.system"), version), Row(T("info.model"), model),
                Row(T("new_device.field.name"), label)));
        }

        var licenses = entry.Items("licenses").Where(l => !l.Flag("accepted")).Select(l => l.Str("id")).ToArray();
        var checks = new List<CheckBox>();
        var submit = create ?? ActionButton("setup.install", () => { }, true);
        void Enable() => submit.IsEnabled = checks.All(c => c.IsChecked == true) &&
            (!custom || model!.SelectedIndex >= 0 && version!.SelectedIndex >= 0 && !string.IsNullOrWhiteSpace(label.Text));
        foreach (var id in licenses)
        {
            var accept = new CheckBox { Content = T("setup.accept") };
            accept.IsEnabled = false;
            accept.Click += (_, _) => Enable();
            var read = Btn(id, async () =>
            {
                try
                {
                    var license = await api.GetAsync("/v0/platform-setup-licenses/" + Uri.EscapeDataString(id), ct);
                    if (ct.IsCancellationRequested) return;
                    var text = new TextBox { Text = license.Str("text"), IsReadOnly = true, TextWrapping = TextWrapping.Wrap,
                        Height = 198, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
                    if (!panel.Children.Contains(accept)) return;
                    panel.Children.Insert(panel.Children.IndexOf(accept), text);
                    accept.IsEnabled = text.Text.Length > 0;
                }
                catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
                catch (Exception ex) { if (!ct.IsCancellationRequested) Notify(ErrorText(ex)); }
            });
            checks.Add(accept);
            panel.Children.Add(read.Place(H.Left));
            panel.Children.Add(accept.MarginOf(0, 4, 0, 12));
        }

        label.TextChanged += (_, _) => Enable();
        if (model != null) model.SelectionChanged += (_, _) => Enable();
        void Submit()
        {
            if (ct.IsCancellationRequested) return;
            var payload = new Dictionary<string, object> { ["platform"] = "android", ["confirm"] = true };
            if (licenses.Length > 0) payload["acceptedLicenses"] = licenses;
            if (custom)
            {
                payload["model"] = supported[model!.SelectedIndex].Str("id");
                var systemChoice = systems[version!.SelectedIndex];
                payload["systemVersion"] = systemChoice.Str("build") is { Length: > 0 } build ? build : systemChoice.Str("version");
                payload["deviceName"] = label.Text.Trim();
            }
            var details = Txt(T("setup.confirm"), 14);
            details.TextWrapping = TextWrapping.Wrap;
            Dialog(T(custom ? "new_device.create" : "setup.install"), details,
                ActionButton(custom ? "new_device.create" : "setup.install", () =>
                {
                    if (custom) NewDevice(); else SettingsPage(1);
                    _ = SetupActionAsync(api, "/v0/platform-setup-jobs", payload, Lifetime);
                }, true));
        }
        Enable();
        if (create != null) create.Tag = (Action)Submit;
        else
        {
            submit.Click += (_, _) => Submit();
            panel.Children.Add(submit.Place(H.Right).MarginOf(0, 12));
        }
    }

    async Task SetupActionAsync(TrailClient api, string path, object request, CancellationToken ct)
    {
        try { await api.PostAsync(path, request, ct); }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (Exception error) { if (!ct.IsCancellationRequested) Notify(ErrorText(error)); }
    }
}
