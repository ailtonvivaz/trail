using Microsoft.Win32;
using System.Security.Cryptography;
using System.Text;

namespace TrailDesktop;

sealed partial class Shell
{
    // A file keeps its own form and last result. Live runs belong to devices,
    // including runs started by another client or whose window was closed.
    sealed class ScenarioPage(Window panel, string? file)
    {
        public readonly Window Panel = panel;
        public readonly string? File = file;
        public string Source = "", Digest = "";
        public string? Target, Error;
        public string? InventoryTarget;
        public CancellationTokenSource? InventoryFeed;
        public HashSet<string>? Installed;
        public JsonElement Validation, Run;
        public bool Busy;
        public readonly Dictionary<string, Func<string>> Fields = [];
        public bool Active => Run.Str("verdict") == "running";
        public string FileName => File == null ? Run.Field("scenario").Str("fileName") : Path.GetFileName(File);
        public string Title => Validation.Field("summary").Str("name") is { Length: > 0 } title ? title :
            Run.Field("scenario").Str("name") is { Length: > 0 } name ? name : FileName;
    }

    readonly List<ScenarioPage> scenarioPages = [];
    bool expandedSteps;

    string[] startupScenarios;

    internal static string[] ScenarioPaths(string[] args)
    {
        var paths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var arg in args)
        {
            if (!Path.GetExtension(arg).Equals(".trail", StringComparison.OrdinalIgnoreCase)) continue;
            try { paths.Add(Path.GetFullPath(arg)); }
            catch (Exception ex) when (ex is ArgumentException or NotSupportedException or PathTooLongException)
            {
                System.Diagnostics.Debug.WriteLine($"Invalid scenario path: {ex.GetType().Name}");
            }
        }
        return paths.ToArray();
    }

    // Wait for the first inventory so validation can select a compatible device.
    void OpenStartupScenarios()
    {
        if (startupScenarios.Length == 0) return;
        var files = startupScenarios;
        startupScenarios = [];
        foreach (var file in files) OpenScenarioFile(file);
    }

    void OpenScenario()
    {
        if (drawerNav) Dismiss();
        var picker = new OpenFileDialog
        {
            Title = T("command.open_scenario"), Filter = T("scenario") + "|*.trail",
            CheckFileExists = true, Multiselect = false
        };
        if (picker.ShowDialog(Window) == true) OpenScenarioFile(picker.FileName);
    }

    void OpenScenarioFile(string path)
    {
        var page = scenarioPages.Find(item => StringComparer.OrdinalIgnoreCase.Equals(item.File, path));
        if (page == null)
        {
            page = AddScenario(path);
            page.Target = device?.Id;
        }
        page.Panel.Show();
        page.Panel.Activate();
        if (!page.Active && !page.Busy) _ = ValidateFileAsync(page);
    }

    ScenarioPage AddScenario(string? path)
    {
        var panel = ActivityWindow(T("scenario"), 544, 600);
        var page = new ScenarioPage(panel, path);
        scenarioPages.Add(page);
        panel.Closed += (_, _) =>
        {
            StopInventory(page);
            scenarioPages.Remove(page);
            page.Fields.Clear();
        };
        return page;
    }

    void ViewRun(JsonElement run)
    {
        var page = scenarioPages.Find(item => item.Run.Str("id") == run.Str("id"));
        if (page == null)
        {
            page = AddScenario(null);
            page.Run = run;
            page.Target = run.Field("device").Str("id");
        }
        RenderScenario(page);
        page.Panel.Show();
        page.Panel.Activate();
    }

    async Task ValidateFileAsync(ScenarioPage page)
    {
        if (client == null || activity == null)
        {
            page.Error = T("activity.disconnected");
            RenderScenario(page);
            return;
        }
        var token = activity.Token;
        page.Busy = true;
        page.Error = null;
        page.Fields.Clear();
        page.Validation = default;
        page.Source = page.Digest = "";
        page.Run = default;
        RenderScenario(page);
        try
        {
            var source = await File.ReadAllTextAsync(page.File!, new UTF8Encoding(false, true), token);
            var validation = await client.PostAsync("/v0/scenario-validations",
                new { source, fileName = page.FileName }, token);
            if (token.IsCancellationRequested || !scenarioPages.Contains(page)) return;
            page.Source = source;
            page.Digest = Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(source)));
            page.Validation = validation;
            var target = FittingDevices(page).FirstOrDefault(d => d.Id == page.Target) ??
                FittingDevices(page).FirstOrDefault(d => d.On) ?? FittingDevices(page).FirstOrDefault();
            page.Target = target?.Id;
            if (page.Target != null && latestRuns.TryGetValue(page.Target, out var current)
                && current.Field("scenario").Str("sha256") == page.Digest) page.Run = current;
        }
        catch (Exception error)
        {
            page.Error = token.IsCancellationRequested ? T("activity.disconnected") :
                error is IOException or UnauthorizedAccessException or DecoderFallbackException
                    ? T("scenario.readError") : ErrorText(error);
        }
        finally
        {
            page.Busy = false;
            if (scenarioPages.Contains(page)) RenderScenario(page);
        }
    }

    IEnumerable<Device> FittingDevices(ScenarioPage page)
    {
        string platform = page.Validation.Field("summary").Str("platform");
        return devices.Where(d => d.Available && (platform.Length == 0 || platform == (d.Android ? "android" : "ios")));
    }

    void RefreshScenarios()
    {
        foreach (var page in scenarioPages)
        {
            if (!page.Panel.IsVisible || page.Busy) continue;
            if (page.Target == null) page.Target = FittingDevices(page).FirstOrDefault()?.Id;
            RenderScenario(page);
        }
    }

    static void StopInventory(ScenarioPage page)
    {
        page.InventoryFeed?.Cancel();
        page.InventoryFeed?.Dispose();
        page.InventoryFeed = null;
        page.InventoryTarget = null;
        page.Installed = null;
    }

    void WatchScenarioApps(ScenarioPage page, Device? target)
    {
        // Reading applications opens the device. Only watch the chosen target
        // while a person is preparing to run a validated file on it.
        string? id = target is { Eligible: true } && !page.Busy && !page.Active &&
            page.Validation.Flag("valid") && page.File != null && activity != null ? target.Id : null;
        if (page.InventoryTarget == id) return;
        StopInventory(page);
        if (id == null || activity == null) return;
        page.InventoryTarget = id;
        page.InventoryFeed = CancellationTokenSource.CreateLinkedTokenSource(activity.Token);
        _ = WatchActivityAsync(new { topic = "applications", deviceId = id }, value =>
        {
            page.Installed = value.Items("applications").Select(item => item.Str("applicationId")).ToHashSet();
            if (page.Panel.IsVisible && !page.Busy) RenderScenario(page);
        }, page.InventoryFeed.Token);
    }

    async Task StartScenarioDeviceAsync(ScenarioPage page, Device target)
    {
        if (page.Busy || activity == null || page.Target != target.Id || target.On) return;
        var token = activity.Token;
        page.Busy = true;
        page.Error = null;
        RenderScenario(page);
        try
        {
            await PowerAsync(target, true);
        }
        catch (Exception error)
        {
            if (!token.IsCancellationRequested)
                page.Error = T("scenario.notice.start_failed %@").Replace("%@", target.Name) + " " + ErrorText(error);
        }
        finally
        {
            page.Busy = false;
            if (scenarioPages.Contains(page)) RenderScenario(page);
        }
    }

    void ReceiveRun(JsonElement run)
    {
        string id = run.Field("device").Str("id");
        var previous = latestRuns.GetValueOrDefault(id);
        if (previous.Str("id") == run.Str("id") && previous.Str("verdict") != "running"
            && run.Str("verdict") == "running") return;
        latestRuns[id] = run;
        bool finished = previous.Str("id") == run.Str("id") &&
            previous.Str("verdict") == "running" && run.Str("verdict") != "running";
        foreach (var page in scenarioPages.Where(page => page.Target == id).ToArray())
        {
            if (page.Run.Str("id") == run.Str("id") || (page.Digest.Length > 0 &&
                page.Digest == run.Field("scenario").Str("sha256") && !page.Busy))
            {
                page.Run = run;
            }
            if (!page.Busy && page.Panel.IsVisible) RenderScenario(page);
        }
        if (device?.Id == id)
        {
            if (previous.Str("verdict") != "running" && Running) expandedSteps = false;
            if (!inLibrary && (Running || finished)) Mirror();
            if (finished)
            {
                var result = T("scenario.toast." + ResultKey(run));
                Notify(result);
                toast.Child = Line(Txt(result, 14, true).MarginOf(12),
                    ActionButton("scenario.toast.view", () => { toast.Visibility = Visibility.Collapsed; ViewRun(run); })
                        .MarginOf(8, 4, 4, 4));
            }
        }
    }

    static string ResultKey(JsonElement run) => run.Str("verdict") switch
    {
        "passed" => "passed", "cancelled" => "stopped", _ => "failed"
    };

    async Task StartRunAsync(ScenarioPage page, Device target, Dictionary<string, string> env)
    {
        if (client == null || activity == null || page.Busy || page.Active) return;
        var token = activity.Token;
        var summary = page.Validation.Field("summary");
        var apps = summary.Items("erasesDataFor").Select(id => id.ToString()).ToArray();
        bool confirm = apps.Length > 0;
        if (confirm && MessageBox.Show(page.Panel,
            T("scenario.notice.erases") + Environment.NewLine + string.Join(Environment.NewLine, apps),
            T("scenario.erase.title %@").Replace("%@", target.Name),
            MessageBoxButton.OKCancel, MessageBoxImage.Warning, MessageBoxResult.Cancel) != MessageBoxResult.OK) return;
        if (token.IsCancellationRequested || page.Target != target.Id || page.Busy || page.Active ||
            !scenarioPages.Contains(page) || !devices.Contains(target) || !target.Eligible || target.Agent) return;
        page.Busy = true;
        page.Error = null;
        RenderScenario(page);
        try
        {
            // Send the exact source that was validated and confirmed. A changed file
            // must be opened again so the person sees its new steps before running.
            var result = await client.PostAsync("/v0/scenario-runs", new
            {
                deviceId = target.Id, source = page.Source, fileName = page.FileName, env
            }, token, confirm);
            if (token.IsCancellationRequested) return;
            var run = result.Field("run");
            if (run.Str("id").Length == 0)
            {
                page.Validation = result;
                page.Run = default;
                return;
            }
            var latest = latestRuns.GetValueOrDefault(target.Id);
            bool alreadyObserved = latest.Str("id") == run.Str("id");
            page.Run = alreadyObserved ? latest : run;
            if (!alreadyObserved) ReceiveRun(run);
            page.Fields.Clear();
            if (page.Active && scenarioPages.Contains(page))
            {
                page.Panel.Hide();
                var selected = devices.Find(d => d.Id == target.Id);
                if (selected != null) Select(selected);
                Window.Activate();
            }
        }
        catch (Exception error)
        {
            page.Error = token.IsCancellationRequested ? T("activity.disconnected") : ErrorText(error);
        }
        finally
        {
            page.Busy = false;
            env.Clear();
            if (scenarioPages.Contains(page) && !page.Active)
            {
                RenderScenario(page);
                if (!token.IsCancellationRequested) page.Panel.Show();
            }
        }
    }

    readonly HashSet<string> stoppingRuns = [];
    async Task StopRunAsync(JsonElement run)
    {
        string runId = run.Str("id");
        if (client == null || activity == null || run.Str("verdict") != "running" || !stoppingRuns.Add(runId)) return;
        var token = activity.Token;
        try
        {
            var response = await client.PostAsync("/v0/scenario-run-cancellations", new { runId }, token);
            if (!token.IsCancellationRequested) ReceiveRun(response.Field("run"));
        }
        catch (Exception error)
        {
            if (!token.IsCancellationRequested) Notify(ErrorText(error));
        }
        finally { stoppingRuns.Remove(runId); }
    }
}
