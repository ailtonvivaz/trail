using System.Diagnostics;

namespace TrailDesktop;

sealed partial class Shell
{
    static readonly string[] Agents = ["codex", "claude-code"];
    static string AgentTitle(string id) => id == "codex" ? "agent.codex" : "agent.claude";

    // Only offer a connection for an explicitly detected, unregistered agent.
    // A conflicting or unreadable registration is left alone.
    internal static string[] AvailableAgents(string status)
    {
        var found = new HashSet<string>();
        string? current = null;
        bool detected = false;
        using var reader = new StringReader(status);
        while (reader.ReadLine() is { } line)
        {
            if (!line.StartsWith(' '))
            {
                current = Agents.FirstOrDefault(id => line.StartsWith(id + " (", StringComparison.Ordinal));
                detected = false;
            }
            else if (current != null)
            {
                var fields = line.Split(' ', StringSplitOptions.RemoveEmptyEntries);
                if (fields is ["detected", "true"]) detected = true;
                if (detected && fields is ["mcp", "not", "registered"]) found.Add(current);
            }
        }
        return Agents.Where(found.Contains).ToArray();
    }

    bool readingAgents, refreshAgents;
    async Task RefreshAgentsAsync()
    {
        if (readingAgents) { refreshAgents = true; return; }
        readingAgents = true;
        try
        {
            do
            {
                refreshAgents = false;
                using var timeout = CancellationTokenSource.CreateLinkedTokenSource(Lifetime);
                timeout.CancelAfter(TimeSpan.FromSeconds(10));
                var info = new ProcessStartInfo(Path.Combine(AppContext.BaseDirectory, "trail.exe"))
                {
                    CreateNoWindow = true, UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true,
                    ArgumentList = { "integrations", "status" }
                };
                using var process = Process.Start(info) ?? throw new IOException();
                var output = process.StandardOutput.ReadToEndAsync(timeout.Token);
                await Task.WhenAll(output, process.StandardError.BaseStream.CopyToAsync(Stream.Null, timeout.Token),
                    process.WaitForExitAsync(timeout.Token));
                if (process.ExitCode != 0) throw new IOException("Agent status failed.");
                var ids = AvailableAgents(await output);
                if (!ids.SequenceEqual(agentOffers))
                {
                    agentOffers = ids;
                    offerIndex = 0;
                    DrawOffers();
                }
            } while (refreshAgents && !Lifetime.IsCancellationRequested);
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException or System.ComponentModel.Win32Exception or OperationCanceledException)
        {
            Debug.WriteLine($"Agent status unavailable: {ex.GetType().Name}");
            agentOffers = [];
            DrawOffers();
        }
        finally { readingAgents = false; }
    }


    void AgentsPage(StackPanel panel, string? preferred)
    {
        var info = Txt(T("agents.summary"), 14, false, Muted);
        info.TextWrapping = TextWrapping.Wrap;
        panel.Children.Add(info);
        foreach (var agent in Agents.OrderByDescending(id => id == preferred))
        {
            string title = AgentTitle(agent);
            var card = Stack(Txt(T(title), 15, true).MarginOf(0, 16, 0, 12));
            var feedback = Txt("", 13, false, Muted);
            feedback.TextWrapping = TextWrapping.Wrap;
            foreach (var (operation, key) in new[] { ("install-skill", "agent.skill"), ("connect", "agent.mcp") })
            {
                var command = ActionButton("agent.install", () => { });
                command.MinWidth = 110;
                var uninstall = ActionButton("agent.remove", () => { });
                var row = Pair(Txt(T(key)), Line(command, uninstall.MarginOf(6)));
                card.Children.Add(row.MarginOf(0, 4));
                command.Click += (_, _) => _ = ChangeAgentAsync(agent, operation, false, card, feedback);
                uninstall.Click += (_, _) => _ = ChangeAgentAsync(agent, operation, true, card, feedback);
            }
            card.Children.Add(feedback.MarginOf(0, 8));
            panel.Children.Add(card);
        }
        panel.Children.Add(Rule().MarginOf(0, 18, 0, 12));
        panel.Children.Add(Txt(T("agents.toolsets"), 14, true));
        if (client == null)
        {
            panel.Children.Add(Txt(connectionIssue ?? T("connection.wait")));
            return;
        }
        var enabled = Txt("", 13, false, Muted).MarginOf(0, 8);
        enabled.TextWrapping = TextWrapping.Wrap;
        var source = CancellationTokenSource.CreateLinkedTokenSource(Lifetime);
        enabled.Unloaded += (_, _) => { source.Cancel(); source.Dispose(); };
        panel.Children.Add(enabled);
        _ = ReadToolsetsAsync(client, enabled, source.Token);
    }

    async Task ReadToolsetsAsync(TrailClient api, TextBlock label, CancellationToken ct)
    {
        try
        {
            await api.ObserveAsync([new { topic = "toolsets" }], update =>
            {
                if (!ct.IsCancellationRequested)
                    label.Text = string.Join(", ", update.Field("value").Items("enabled").Select(item => item.GetString()));
            }, ct);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (Exception error) { if (!ct.IsCancellationRequested) label.Text = ErrorText(error); }
    }

    // The CLI owns the agent configuration, including conflict detection and the path it registers.
    async Task ChangeAgentAsync(string agent, string operation, bool remove, StackPanel page, TextBlock feedback)
    {
        if (!page.IsEnabled) return;
        page.IsEnabled = false;
        feedback.Text = T("agent.pending");
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(Lifetime);
        deadline.CancelAfter(TimeSpan.FromMinutes(1));
        try
        {
            var cli = Path.Combine(AppContext.BaseDirectory, "trail.exe");
            var info = new ProcessStartInfo(cli)
            {
                CreateNoWindow = true, UseShellExecute = false, RedirectStandardError = true, RedirectStandardOutput = true,
                ArgumentList = { "integrations", operation, agent }
            };
            if (remove) info.ArgumentList.Add("--remove");
            using var process = Process.Start(info) ?? throw new IOException();
            var ct = deadline.Token;
            await Task.WhenAll(process.StandardOutput.BaseStream.CopyToAsync(Stream.Null, ct),
                process.StandardError.BaseStream.CopyToAsync(Stream.Null, ct), process.WaitForExitAsync(ct));
            if (process.ExitCode == 0 && operation == "connect") _ = RefreshAgentsAsync();
            feedback.Text = T(process.ExitCode == 0 ? remove ? "agent.removed" : "agent.installed" : "agent.error");
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException or System.ComponentModel.Win32Exception or OperationCanceledException)
        {
            if (!lifetime.IsCancellationRequested) feedback.Text = ErrorText(ex);
        }
        finally { page.IsEnabled = true; }
    }
}
