using Debug = System.Diagnostics.Debug;

namespace TrailDesktop;

internal sealed record SidebarSetup(string Phase, bool Failed, double? Progress, bool DeviceMissing)
{
    internal bool CanCancel => Cancellable(Phase);
    internal static bool Cancellable(string phase) => phase is "preparing" or "downloading" or "waiting_network" or "stalled";

    internal static SidebarSetup? Read(JsonElement snapshot)
    {
        var entry = snapshot.Items("platforms").FirstOrDefault(p => p.Str("platform") == "android");
        var job = entry.Field("job");
        string phase = job.Str("outcome") == "" ? job.Str("phase") : "";
        bool failed = job.Str("outcome") == "failed";
        if (phase == "" && !failed && entry.Str("status") != "needs_action") return null;
        double? progress = null;
        if (job.Field("bytesTotal") is { ValueKind: JsonValueKind.Number } total && total.GetDouble() > 0 &&
            job.Field("bytesDone") is { ValueKind: JsonValueKind.Number } done)
            progress = Math.Clamp(done.GetDouble() / total.GetDouble(), 0, 1);
        return new(phase, failed, progress, entry.Str("reason") == "device_missing");
    }

    internal static string? AdbIssue(JsonElement snapshot)
    {
        foreach (var probe in snapshot.Items("probes").Where(p => p.Str("platform") == "android"))
        foreach (var check in probe.Items("hostChecks"))
        {
            if (check.Str("status") is not ("attention" or "blocked")) continue;
            switch (check.Field("diagnostic").Str("code"))
            {
                case "adb_server_unavailable": return "sidebar.footer.adb_unavailable";
                case "adb_server_version_mismatch": return "sidebar.footer.adb_mismatch";
            }
        }
        return null;
    }
}

sealed partial class Shell
{
    StackPanel? offers, pending;
    SidebarSetup? androidSetup;
    ProgressBar? sidebarProgress;
    string? adbIssue;
    bool restartingAdb;
    string[] agentOffers = [];
    readonly HashSet<string> dismissedOffers = [];
    int offerIndex;

    void ObserveSidebar(CancellationToken token)
    {
        _ = WatchActivityAsync(new { topic = "platformSetup" }, value =>
        {
            var next = SidebarSetup.Read(value);
            if (androidSetup == next) return;
            // Progress events must not replace the cancel button under the pointer.
            if (next != null && sidebarProgress != null && androidSetup?.Phase == next.Phase)
            {
                androidSetup = next;
                sidebarProgress.IsIndeterminate = !next.Progress.HasValue;
                sidebarProgress.Value = next.Progress ?? 0;
                return;
            }
            androidSetup = next;
            DrawPending();
        }, token);
        _ = WatchActivityAsync(new { topic = "hostReadiness" }, value =>
        {
            var issue = SidebarSetup.AdbIssue(value);
            if (issue == adbIssue) return;
            adbIssue = issue;
            DrawPending();
        }, token);
    }

    FrameworkElement SidebarFooter(bool compact)
    {
        offers = compact ? null : Stack();
        pending = Stack();
        var content = Stack();
        if (offers != null) content.Children.Add(offers);
        content.Children.Add(pending);
        DrawOffers();
        DrawPending();
        return Scroll(content);
    }

    void DrawOffers(int move = 0)
    {
        if (offers == null) return;
        offers.Children.Clear();
        var visible = agentOffers.Where(id => !dismissedOffers.Contains(id)).ToArray();
        if (visible.Length == 0) return;
        offerIndex = Math.Min(offerIndex, visible.Length - 1);
        string agent = visible[offerIndex];
        var close = Tool("close", T("sidebar.footer.dismiss"), () =>
        {
            dismissedOffers.Add(agent);
            SavePreferences();
            DrawOffers();
        });
        var title = Line(Icon("deep-links", 16, AccentText), Txt(T("sidebar.footer.offer.agent.title"), 14, true).MarginOf(8));
        var detail = Txt(string.Format(T("sidebar.footer.offer.agent.detail"), T(AgentTitle(agent))), 13, false, Muted);
        var connect = ActionButton("sidebar.footer.offer.agent.action", () => SettingsPage(2, agent));
        var card = Stack(Pair(title, close), detail, connect.Place(H.Left).MarginOf(0, 8));
        var front = Box(card.MarginOf(12, 4, 6, 12), "ControlSolidFillColorDefaultBrush", 10, Edge);
        if (visible.Length == 1)
        {
            offers.Children.Add(front.MarginOf(10, 8, 10, 10));
            return;
        }
        var back = Box(null, Hover, 10, Edge).MarginOf(6, 18, 6);
        offers.Children.Add(Layers(back, front.MarginOf(0, 0, 0, 8)).MarginOf(10, 8, 10));
        void Move(int delta)
        {
            offerIndex = (offerIndex + visible.Length + delta) % visible.Length;
            DrawOffers(delta);
        }
        var left = Icon("chevron-right", 12, Muted);
        left.LayoutTransform = new ScaleTransform(-1, 1);
        var page = Txt(string.Format(T("sidebar.footer.page"), offerIndex + 1, visible.Length), 12, false, Muted);
        var previous = Btn(left, () => Move(-1), T("sidebar.footer.previous")).Size(36, 32);
        var next = Btn(Icon("chevron-right", 12, Muted), () => Move(1), T("sidebar.footer.next")).Size(36, 32);
        offers.Children.Add(Line(previous, page, next).Place(H.Center).MarginOf(0, 0, 0, 4));
        if (move != 0) (move < 0 ? previous : next).Focus();
    }

    void DrawPending()
    {
        if (pending == null) return;
        pending.Children.Clear();
        sidebarProgress = null;
        if (filter == 2 || client == null) return;
        void Row(string icon, string title, string detail, Action show, FrameworkElement control)
        {
            var glyph = Icon(icon, 17, icon == "warning-fill" ? "SystemFillColorCautionBrush" : Ink);
            var label = T(title) + " · " + detail;
            pending.Children.Add(Rule());
            if (offers == null)
            {
                pending.Children.Add(Btn(glyph, show, label).Size(48, 40).Place(H.Center));
                return;
            }
            var details = Btn(Line(glyph, Txt(T(title)).MarginOf(10)), show, label);
            details.HorizontalContentAlignment = H.Left;
            pending.Children.Add(Pair(details, control).MarginOf(8, 5, 12, 5));
        }

        if (androidSetup is { } setup)
        {
            void Platforms() => SettingsPage(1);
            string detail = T(setup.Failed ? "setup.failed" :
                setup.DeviceMissing ? "setup.device_missing" : "settings.platforms.status.not_configured");
            FrameworkElement control = ActionButton("sidebar.footer.setup", Platforms);
            if (setup.Phase != "")
            {
                detail = LabelOrDefault("setup.phase." + setup.Phase, "tools.pending");
                var bar = new ProgressBar { Width = 55, Height = 5, Maximum = 1, Value = setup.Progress ?? 0,
                    IsIndeterminate = !setup.Progress.HasValue, VerticalAlignment = V.Center, ToolTip = detail };
                Name(bar, detail);
                sidebarProgress = bar;
                var running = Line(bar);
                running.MinHeight = 32;
                if (setup.CanCancel)
                {
                    var cancel = Btn(Icon("error-fill", 16, Muted), () =>
                    {
                        if (client != null && connection != null && androidSetup?.CanCancel == true)
                            _ = SetupActionAsync(client, "/v0/platform-setup-cancellations", new { platform = "android" }, connection.Token);
                    }, T("action.cancel"));
                    running.Children.Add(cancel.Size(32, 32));
                }
                control = running;
            }
            Row(setup.Failed ? "warning-fill" : "android-phone", "settings.platforms.android", detail, Platforms, control);
        }
        if (adbIssue != null)
        {
            var action = ActionButton("sidebar.footer.restart", ConfirmAdbRestart);
            action.IsEnabled = !restartingAdb;
            Row("warning-fill", "sidebar.footer.adb", T(adbIssue), ConfirmAdbRestart, action);
        }
    }

    void ConfirmAdbRestart()
    {
        if (adbIssue == null || restartingAdb || connection == null || client == null) return;
        var token = connection.Token;
        var api = client;
        var warning = Txt(T("sidebar.footer.restart_warning"));
        warning.TextWrapping = TextWrapping.Wrap;
        var body = Stack(Txt(T(adbIssue), 14, true).MarginOf(0, 0, 0, 10), warning);
        Dialog(T("sidebar.footer.adb"), body, ActionButton("sidebar.footer.restart_confirm", async () =>
        {
            Dismiss();
            if (token.IsCancellationRequested || adbIssue == null || restartingAdb) return;
            restartingAdb = true;
            DrawPending();
            try { await api.RestartAdbAsync(token); }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { Debug.WriteLine("ADB restart disconnected."); }
            catch (Exception ex) { if (!token.IsCancellationRequested) Notify(ErrorText(ex)); }
            finally { restartingAdb = false; DrawPending(); }
        }));
    }
}
