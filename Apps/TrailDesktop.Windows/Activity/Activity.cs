namespace TrailDesktop;

sealed partial class Shell
{
    CancellationTokenSource? activity;
    readonly Dictionary<string, CancellationTokenSource> runFeeds = [];
    readonly Dictionary<string, JsonElement> latestRuns = [];
    readonly HashSet<string> captureRequests = [];
    JsonElement[] captures = [];
    string? libraryError;
    bool libraryReady;

    JsonElement CurrentRecording => captures.FirstOrDefault(item =>
        item.Str("deviceId") == device?.Id && item.Str("phase") == "recording");
    bool Recording => CurrentRecording.Str("captureId").Length != 0;
    JsonElement CurrentRun => device == null ? default : latestRuns.GetValueOrDefault(device.Id);
    bool Running => CurrentRun.Str("verdict") == "running";

    void StartActivity()
    {
        CloseActivity();
        activity = CancellationTokenSource.CreateLinkedTokenSource(Lifetime);
        SyncActivity();
        ObserveSidebar(activity.Token);
        _ = WatchActivityAsync(new { topic = "captures" }, UpdateLibrary, activity.Token, gallery: true);
    }

    void SyncActivity()
    {
        if (activity == null) return;
        var ids = devices.Select(d => d.Id).ToHashSet();
        foreach (var id in runFeeds.Keys.Where(key => !ids.Contains(key)).ToArray())
        {
            runFeeds[id].Cancel();
            runFeeds[id].Dispose();
            runFeeds.Remove(id);
            latestRuns.Remove(id);
        }
        foreach (string id in ids)
        {
            if (runFeeds.ContainsKey(id)) continue;
            var feed = CancellationTokenSource.CreateLinkedTokenSource(activity.Token);
            runFeeds.Add(id, feed);
            _ = WatchActivityAsync(new { topic = "scenarioRun", deviceId = id }, value =>
            {
                var run = value.Field("run");
                if (run.Field("device").Str("id") == id) ReceiveRun(run);
            }, feed.Token);
        }
        RefreshScenarios();
    }

    async Task WatchActivityAsync(object topic, Action<JsonElement> update, CancellationToken token, bool gallery = false)
    {
        if (client == null) return;
        void Failure(Exception error)
        {
            if (gallery)
            {
                libraryError = ErrorText(error);
                DrawGallery();
            }
            else Notify(ErrorText(error));
        }
        try
        {
            await client.ObserveAsync([topic], message =>
            {
                if (token.IsCancellationRequested) return;
                var value = message.Field("value");
                if (value.Str("state") == "unavailable")
                {
                    var error = value.Field("error");
                    if (error.Str("code").Length > 0) Failure(new TrailException(error.Str("code")));
                    return;
                }
                if (value.Flag("available") || value.Str("state") == "available") value = value.Field("data");
                if (value.ValueKind == JsonValueKind.Object) update(value);
            }, token);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested)
        {
            System.Diagnostics.Debug.WriteLine("Activity subscription ended.");
        }
        catch (Exception error)
        {
            if (!token.IsCancellationRequested) Failure(error);
        }
    }

    void CloseActivity()
    {
        activity?.Cancel();
        activity?.Dispose();
        activity = null;
        androidSetup = null;
        adbIssue = null;
        DrawPending();
        foreach (var source in runFeeds.Values) source.Dispose();
        runFeeds.Clear();
        latestRuns.Clear();
        stoppingRuns.Clear();
        foreach (var page in scenarioPages) StopInventory(page);
        foreach (var page in scenarioPages.Where(p => p.Active).ToArray())
        {
            page.Run = default;
            page.Error = T("activity.disconnected");
            if (!page.Panel.IsVisible && !Lifetime.IsCancellationRequested) page.Panel.Show();
        }
        captureRequests.Clear();
        captures = [];
        libraryReady = false;
        libraryError = null;
        RefreshScenarios();
        DrawGallery();
    }

    Window ActivityWindow(string title, double width, double height)
    {
        var panel = new Window
        {
            Owner = Window, Icon = Window.Icon, Title = title,
            FontFamily = Window.FontFamily, FontSize = Window.FontSize,
            MinWidth = 480, MinHeight = 380, Width = width, Height = height,
            MaxHeight = Math.Max(380, SystemParameters.WorkArea.Height),
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            UseLayoutRounding = true, SnapsToDevicePixels = true
        };
        panel.Fill(Base);
        panel.SetResourceReference(Control.ForegroundProperty, Ink);
        return panel;
    }

    void UpdateLibrary(JsonElement data)
    {
        string old = CurrentRecording.Str("captureId");
        libraryReady = true;
        libraryError = null;
        captures = data.Items("captures").ToArray();
        if (old != CurrentRecording.Str("captureId") && !inLibrary) Mirror();
        DrawGallery();
    }

    void Screenshot() => _ = ChangeCaptureAsync("image");
    void Record() => _ = ChangeCaptureAsync("video");

    async Task ChangeCaptureAsync(string kind)
    {
        if (client == null || device == null || activity == null) return;
        var target = device;
        var token = activity.Token;
        var captureId = CurrentRecording.Str("captureId");
        bool stop = kind == "video" && captureId.Length > 0;
        string key = target.Id + "/" + kind;
        if ((!target.On && !stop) || !captureRequests.Add(key)) return;
        try
        {
            var result = stop
                ? await client.PostAsync("/v0/capture-stops", new { captureId }, token)
                : await client.PostAsync("/v0/captures", new { deviceId = target.Id, kind }, token);
            if (token.IsCancellationRequested) return;
            var capture = result.Field("capture");
            if (kind == "image" && capture.Str("phase") == "ready") Notify(T("captured"));
            else if (stop) Notify(T(capture.Str("phase") == "ready" ? "record.saved" : "gallery.interrupted"));
        }
        catch (Exception error)
        {
            if (!token.IsCancellationRequested) Notify(ErrorText(error));
        }
        finally
        {
            if (!token.IsCancellationRequested) captureRequests.Remove(key);
        }
    }
}
