using System.Text.Json;

namespace TrailDesktop;

static class MonitorChecks
{
    public static void Run()
    {
        AResyncReplacesProvisionalReportsAndRemovesDeletedCrashes();
        NewerSnapshotsAndLiveReportsWin();
        LiveCrashesUseTheSameScopeAsTheQuery();
        NetworkEventsWaitForActiveTraffic();
        NetworkFailuresUseStructuredFields();
        CpuHistoryFollowsTheCurrentProcess();
        SpeechCountsTextElements();
        CameraPrefersObservedSourcesIncludingPending();
    }

    static void CpuHistoryFollowsTheCurrentProcess()
    {
        var history = new Shell.CpuHistory();
        void Sample(int? selectedProcessId, double cpuPercent, int generation = 1) =>
            history.Append(JsonSerializer.SerializeToElement(new
            {
                deviceId = "device", applicationId = "com.example.app", selectedProcessId, generation,
                metrics = new { cpuPercent }
            }));
        Sample(10, 90);
        Sample(11, 5);
        Sample(null, 20);
        Sample(11, 10);
        if (!history.Samples.SequenceEqual(new double[] { 5, 10 }))
            throw new InvalidOperationException("CPU history must exclude previous and unresolved processes.");
        Sample(11, 25, 2);
        if (history.Samples.Single() != 25)
            throw new InvalidOperationException("A new device session must reset the graph.");
    }

    static void SpeechCountsTextElements()
    {
        string speech = string.Concat(Enumerable.Repeat("\U0001F600", 255)) + "a\u0301";
        if (Shell.SpeechLength(speech) != 256 || Shell.SpeechLength(speech + "x") != 257)
            throw new InvalidOperationException("Speech limits count graphemes, including emoji and combined accents.");
    }

    static void CameraPrefersObservedSourcesIncludingPending()
    {
        var description = JsonSerializer.SerializeToElement(new { activeSource = new { kind = "video" } });
        var pending = JsonSerializer.SerializeToElement(new { state = "pending", pendingSource = new { kind = "image" } });
        var stopped = JsonSerializer.SerializeToElement(new { state = "off" });
        if (Shell.CameraSource(default, description).Str("kind") != "video" ||
            Shell.CameraSource(pending, description).Str("kind") != "image" ||
            Shell.CameraSource(stopped, description).ValueKind != JsonValueKind.Undefined)
            throw new InvalidOperationException("A delayed description cannot restore a previous camera source.");
    }

    static JsonElement Crash(string id, string status, string role = "application", string app = "com.example.app",
        string device = "device") => JsonSerializer.SerializeToElement(new
        {
            id, deviceId = device, applicationId = app, processRole = role, completeness = status,
            occurredAt = "2026-01-01T00:00:00Z"
        });

    static JsonElement Reply(params JsonElement[] crashes) => JsonSerializer.SerializeToElement(new { crashes });

    static void AResyncReplacesProvisionalReportsAndRemovesDeletedCrashes()
    {
        var feed = new Shell.CrashFeed("device", "com.example.app");
        feed.ApplySnapshot(feed.BeginSnapshot(), Reply(Crash("one", "provisional"), Crash("two", "complete")));
        var complete = Crash("one", "complete");
        feed.ApplySnapshot(feed.BeginSnapshot(), Reply(complete));
        if (!JsonElement.DeepEquals(complete, feed.Reports.Single()))
            throw new InvalidOperationException("A refresh must repair a lost crash update.");
    }

    static void NewerSnapshotsAndLiveReportsWin()
    {
        var feed = new Shell.CrashFeed("device", "com.example.app");
        var old = feed.BeginSnapshot();
        var current = feed.BeginSnapshot();
        var complete = Crash("one", "complete");
        feed.ApplyEvent(complete);
        feed.ApplySnapshot(current, Reply(Crash("one", "provisional")));
        feed.ApplySnapshot(old, Reply(Crash("two", "complete")));
        if (!JsonElement.DeepEquals(complete, feed.Reports.Single()))
            throw new InvalidOperationException("A late snapshot must not replace live changes.");
    }

    static void LiveCrashesUseTheSameScopeAsTheQuery()
    {
        var feed = new Shell.CrashFeed("device", "com.example.app");
        feed.ApplyEvent(Crash("a", "complete", app: "com.example.other"));
        feed.ApplyEvent(Crash("b", "complete", device: "other"));
        feed.ApplyEvent(Crash("c", "complete", "system"));
        if (feed.Reports.Any()) throw new InvalidOperationException("Unexpected crash outside the selected scope.");
        var unfiltered = new Shell.CrashFeed("device", "");
        unfiltered.ApplyEvent(Crash("d", "complete", "system"));
        unfiltered.ApplyEvent(Crash("e", "complete"));
        if (unfiltered.Reports.Single().Str("id") != "e")
            throw new InvalidOperationException("The device query excludes system processes.");
    }

    static void NetworkEventsWaitForActiveTraffic()
    {
        foreach (var lifecycle in new[] { "starting", "stopping", "failed", "off", "intercepting", "reattach-required" })
        {
            var state = JsonSerializer.SerializeToElement(new { lifecycle, trafficId = "trail-test" });
            string expected = lifecycle is "intercepting" or "reattach-required" ? "trail-test" : "";
            if (Shell.ActiveTrafficId(state) != expected)
                throw new InvalidOperationException($"Wrong network subscription during {lifecycle}.");
        }
    }

    static void NetworkFailuresUseStructuredFields()
    {
        var error = JsonSerializer.SerializeToElement(new
        {
            kind = "error", flowId = "test", failureStage = "connect", failureKind = "timeout",
            errorMessage = "Could not connect to https://example.com/?q=private"
        });
        if (Shell.NetworkLine(error) != "test  connect   timeout")
            throw new InvalidOperationException("A failed connection has neither method nor status.");
        var request = JsonSerializer.SerializeToElement(new
        {
            kind = "request", flowId = "test", method = "GET", url = "https://example.com/index?q=private#anchor"
        });
        if (Shell.NetworkLine(request) != "test  GET   example.com/index")
            throw new InvalidOperationException("Network rows must omit query and fragment.");
        var response = JsonSerializer.SerializeToElement(new { kind = "response", flowId = "test", status = 204 });
        if (Shell.NetworkLine(response) != "test  204")
            throw new InvalidOperationException("A response has no request method or URL.");
    }
}
