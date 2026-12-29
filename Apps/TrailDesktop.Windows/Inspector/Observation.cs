using System.Collections.ObjectModel;
using System.Text.Json;

namespace TrailDesktop;

sealed partial class Shell
{
    internal sealed class CrashFeed(string deviceId, string applicationId)
    {
        readonly Dictionary<string, JsonElement> records = [];
        HashSet<string>? changed;
        int generation;

        internal IEnumerable<JsonElement> Reports => records.Values
            .OrderByDescending(c => c.Field("occurredAt").Timestamp()).Take(50);

        internal int BeginSnapshot()
        {
            changed = [];
            return ++generation;
        }

        internal bool ApplySnapshot(int request, JsonElement reply)
        {
            if (request != generation || changed == null) return false;
            // Keep observations received while the authoritative query was in flight.
            foreach (var id in records.Keys.Where(id => !changed.Contains(id)).ToArray()) records.Remove(id);
            foreach (var crash in reply.Items("crashes"))
                if (Matches(crash) && !changed.Contains(crash.Str("id"))) records[crash.Str("id")] = crash;
            changed = null;
            return true;
        }

        bool Matches(JsonElement crash) => crash.Str("deviceId") == deviceId &&
            crash.Str("processRole") != "system" &&
            (applicationId.Length == 0 || crash.Str("applicationId") == applicationId);

        internal bool ApplyEvent(JsonElement crash)
        {
            var id = crash.Str("id");
            if (id.Length == 0 || crash.Str("deviceId") != deviceId) return false;
            if (!Matches(crash))
            {
                if (!records.Remove(id)) return false;
                changed?.Add(id);
                return true;
            }
            changed?.Add(id);
            records[id] = crash;
            if (records.Count > 100)
            {
                var oldest = records.Values.MinBy(c => c.Field("occurredAt").Timestamp()).Str("id");
                records.Remove(oldest);
                changed?.Remove(oldest);
            }
            return true;
        }
    }

    // The starting transition already has an ID, but the broker may not be active yet.
    internal static string ActiveTrafficId(JsonElement state) =>
        state.Str("lifecycle") is "intercepting" or "reattach-required" ? state.Str("trafficId") : "";

    internal static string? NetworkLine(JsonElement item)
    {
        var flow = item.Str("flowId");
        if (flow.Length == 0) return null;
        if (item.Str("kind") == "error")
        {
            // The raw error message may include the full URL, including its query.
            var stage = item.Str("failureStage");
            var kind = item.Str("failureKind");
            return (flow + "  " + (stage.Length > 0 ? stage : T("tools.failed")) + "   " + kind).TrimEnd();
        }
        var method = item.Str("method");
        if (method.Length == 0)
            return item.Field("status") is { ValueKind: JsonValueKind.Number } status ? flow + "  " + status : null;
        var url = item.Str("url");
        string target = Uri.TryCreate(url, UriKind.Absolute, out var address)
            ? address.Host + address.AbsolutePath : "";
        return (flow + "  " + method + "   " + target).TrimEnd();
    }

    internal sealed class CpuHistory
    {
        readonly Queue<double> samples = new();
        (string Device, string Application, long Generation, long Process)? current;
        internal IReadOnlyCollection<double> Samples => samples;

        internal bool Append(JsonElement data)
        {
            if (data.Field("selectedProcessId") is not { ValueKind: JsonValueKind.Number } process ||
                data.Field("generation") is not { ValueKind: JsonValueKind.Number } generation) return false;
            var next = (data.Str("deviceId"), data.Str("applicationId"), generation.GetInt64(), process.GetInt64());
            if (current != next) samples.Clear();
            current = next;
            if (data.Field("metrics").Field("cpuPercent") is not { ValueKind: JsonValueKind.Number } cpu) return false;
            if (samples.Count == 30) samples.Dequeue();
            samples.Enqueue(cpu.GetDouble());
            return true;
        }
    }

    sealed partial class ToolPage
    {
        void Follow(string path, object hello, Action<JsonElement> receive, CancellationToken ct, Action? ended = null)
        {
            void Receive(JsonElement data)
            {
                if (ct.IsCancellationRequested) return;
                switch (data.Str("type"))
                {
                    case "network.events.error":
                    case "logs.error":
                        throw data.Failure();
                    case "network.events.closed":
                    case "logs.closed":
                        Message(T("tools.stream_closed"));
                        break;
                    case "network.events.dropped":
                    case "logs.dropped":
                        Message(T("tools.dropped"));
                        break;
                    default:
                        receive(data);
                        break;
                }
            }
            _ = Run(async () =>
            {
                try { await target.Api.FollowAsync("/v0/" + path, hello, Receive, ct); }
                finally { if (!ct.IsCancellationRequested) ended?.Invoke(); }
            }, ct);
        }

        ListBox EventList(string title, ObservableCollection<string> lines)
        {
            var list = new ListBox
            {
                ItemsSource = lines, FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                FontSize = 12, HorizontalContentAlignment = H.Left
            };
            Name(list, title);
            var clear = Tool("trash", T("log.clear"), () => lines.Clear());
            var heading = Pair(Txt(title, 14, true), clear);
            form.Children.Add(heading.MarginOf(0, 12));
            return list;
        }

        static void Append(ObservableCollection<string> lines, string value)
        {
            const int maxLines = 500;
            if (lines.Count == maxLines) lines.RemoveAt(0);
            lines.Add(value.Length > 4096 ? value[..4096] + "…" : value);
        }

        sealed record LogLine(string Message, string Source, string Level, string Context)
        {
            public static LogLine From(JsonElement item)
            {
                var message = item.Str("message");
                var timestamp = item.Str("sourceTimestamp");
                var display = item.Str("tag");
                if (display.Length == 0) display = item.Str("category");
                if (display.Length == 0) display = item.Str("process");
                var source = item.Str("source");
                var level = item.Str("severity");
                var context = string.Join("  ·  ", new[] { timestamp, display, source switch
                {
                    "javascript" => "JavaScript", "system" => T("log.view.system"), _ => ""
                }, level }.Where(x => x.Length > 0));
                return new(message, source, level, context);
            }

            public ListBoxItem Row(Shell owner)
            {
                var (glyph, brush) = Level switch
                {
                    "critical" or "error" => ("error-fill", Critical),
                    "warning" => ("warning-fill", Ink),
                    "info" or "notice" => ("info-fill", AccentText),
                    _ => ("logs", Muted)
                };
                var summary = Message.Length > 4096 ? Message[..4096] + "…" : Message;
                var heading = Txt(summary, 12);
                heading.FontFamily = new FontFamily("Cascadia Mono, Consolas");
                var content = new DockPanel();
                content.Children.Add(Icon(glyph, 15, brush).Place(H.Left, V.Top).MarginOf(0, 2, 9));
                content.Children.Add(Stack(heading, Txt(Context, 11, false, Muted).MarginOf(0, 3)));
                var row = new ListBoxItem
                {
                    Content = content,
                    Padding = new Thickness(8, 5, 8, 5),
                    Margin = new Thickness(0, 1, 0, 1),
                    HorizontalContentAlignment = H.Stretch,
                    ContextMenu = MenuOf(Option(T("log.view.copy"), "copy", () => owner.Copy(Message))),
                    ToolTip = ToolNote(summary).Size(350, double.NaN)
                };
                Name(row, summary + " " + Context);
                row.Selected += (_, _) => heading.TextWrapping = TextWrapping.Wrap;
                row.Unselected += (_, _) => heading.TextWrapping = TextWrapping.NoWrap;
                return row;
            }
        }

        public void Logs()
        {
            const int capacity = 500;
            var history = new Queue<LogLine>();
            LogLine[]? frozen = null;
            var visible = new Queue<bool>();
            var list = new ListBox
            {
                HorizontalContentAlignment = H.Stretch,
                Background = Brushes.Transparent, BorderThickness = new Thickness(0)
            };
            ScrollViewer.SetHorizontalScrollBarVisibility(list, ScrollBarVisibility.Disabled);
            Name(list, T("inspector.logs"));
            var search = Input("log.view.search");
            var prompt = Line(Icon("search", 15, Muted), Txt(T("log.view.search"), 13, false, Muted).MarginOf(7)).MarginOf(12);
            prompt.IsHitTestVisible = false;
            var emptyText = Txt("", 15, true, Muted).MarginOf(0, 10);
            var empty = Stack(Icon("logs", 28, Muted).Place(H.Center), emptyText).Place(H.Center);
            empty.IsHitTestVisible = false;
            var state = Txt("", 12, true);
            var count = Txt("", 12, false, Muted).MarginOf(9);
            bool live = false, pinned = true, scrollPending = false;
            list.AddHandler(ScrollViewer.ScrollChangedEvent, new ScrollChangedEventHandler((_, e) =>
            {
                if (e.VerticalChange != 0 && e.ExtentHeightChange == 0)
                    pinned = e.VerticalOffset + e.ViewportHeight >= e.ExtentHeight - 0.1;
            }));
            void FollowTail()
            {
                if (!pinned || scrollPending || frozen != null || list.Items.Count == 0) return;
                scrollPending = true;
                _ = list.Dispatcher.InvokeAsync(() =>
                {
                    scrollPending = false;
                    if (pinned && frozen == null && list.Items.Count > 0 && !token.IsCancellationRequested)
                        list.ScrollIntoView(list.Items[list.Items.Count - 1]);
                }, DispatcherPriority.Background);
            }
            int severity = 0, source = 0;
            Button pause = null!, clear = null!;
            pause = Tool("pause", T("log.view.pause"), TogglePause);
            clear = Tool("trash", T("log.clear"), () =>
            {
                history.Clear();
                if (frozen != null) frozen = [];
                Render();
            });
            var level = Choose(T("log.view.severity"), [T("log.view.all"), T("log.view.errors"), T("log.view.warnings"), "Info", "Debug"],
                0, i => { severity = i; Render(); }, double.NaN);
            var origin = Choose(T("source"), [T("log.view.sources"), T("log.view.system"), "JavaScript"],
                0, i => { source = i; Render(); }, double.NaN);
            var filters = new System.Windows.Controls.Primitives.UniformGrid { Rows = 1 };
            filters.Children.Add(level.MarginOf(0, 0, 4));
            filters.Children.Add(origin.MarginOf(4));
            form.Children.Add(Pair(Line(state, count), Line(pause, clear)).MarginOf(0, 7));
            form.Children.Add(Layers(search, prompt).MarginOf(0, 3, 0, 8));
            form.Children.Add(filters);
            form.Children.Add(Layers(list, empty).MarginOf(0, 8));
            FitList(list, 22);
            search.TextChanged += (_, _) => Render();

            void Update()
            {
                state.Text = T(frozen != null ? "log.view.paused" : live ? "log.view.live" : "log.view.waiting");
                state.SetResourceReference(TextBlock.ForegroundProperty, live && frozen == null ? Success : Muted);
                count.Text = $"{list.Items.Count} / {visible.Count}";
                empty.Visibility = list.Items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
                emptyText.Text = T(visible.Count == 0 ? "log.view.empty" : "log.view.none");
                clear.IsEnabled = history.Count > 0 || visible.Count > 0;
                pause.IsEnabled = live || frozen != null;
            }

            void TogglePause()
            {
                frozen = frozen == null ? history.ToArray() : null;
                var title = T(frozen == null ? "log.view.pause" : "log.view.resume");
                pause.Content = Icon(frozen == null ? "pause" : "play");
                Name(pause, title);
                pause.ToolTip = title;
                if (frozen == null)
                {
                    pinned = true;
                    Render();
                    FollowTail();
                }
                else Update();
            }

            bool Matches(LogLine line)
            {
                if (source == 1 && line.Source != "system" || source == 2 && line.Source != "javascript") return false;
                if (severity switch
                {
                    1 => line.Level is not ("critical" or "error"),
                    2 => line.Level != "warning",
                    3 => line.Level is not ("info" or "notice"),
                    4 => line.Level is not ("debug" or "trace"),
                    _ => false
                }) return false;
                var term = search.Text.Trim();
                return line.Message.Contains(term, StringComparison.OrdinalIgnoreCase)
                    || line.Context.Contains(term, StringComparison.OrdinalIgnoreCase);
            }

            void Add(LogLine line)
            {
                if (visible.Count == capacity && visible.Dequeue()) list.Items.RemoveAt(0);
                var row = Matches(line) ? line.Row(shell) : null;
                visible.Enqueue(row != null);
                if (row != null) list.Items.Add(row);
            }

            void Render()
            {
                prompt.Visibility = search.Text.Length == 0 && !search.IsKeyboardFocused ? Visibility.Visible : Visibility.Hidden;
                list.Items.Clear();
                visible.Clear();
                foreach (var line in frozen?.AsEnumerable() ?? history) Add(line);
                Update();
            }
            search.GotKeyboardFocus += (_, _) => prompt.Visibility = Visibility.Hidden;
            search.LostKeyboardFocus += (_, _) => prompt.Visibility = search.Text.Length == 0 ? Visibility.Visible : Visibility.Hidden;
            Update();
            var scope = applicationId == "" ? "device" : "application";
            var open = new
            {
                version = new { major = TrailClient.ProtocolMajor, minor = TrailClient.ProtocolMinor }, type = "logs.follow", requestId = Guid.NewGuid().ToString(),
                deviceId, clientKind = "desktop", clientInstanceId = target.Api.InstanceId, scope,
                applicationId = applicationId == "" ? null : applicationId
            };
            Follow("log-follows", open, frame =>
            {
                if (frame.Str("type") == "logs.opened") { live = true; Update(); return; }
                if (frame.Str("type") != "logs.entry") return;
                live = true;
                var entry = LogLine.From(frame.Field("entry"));
                if (history.Count == capacity) history.Dequeue();
                history.Enqueue(entry);
                if (frozen != null) return;
                Add(entry);
                Update();
                FollowTail();
            }, token, () => { live = false; Update(); });
        }

        public void Crashes()
        {
            var reports = Slot();
            var feed = new CrashFeed(deviceId, applicationId);
            void Render()
            {
                reports.Children.Clear();
                var reportsToShow = feed.Reports.ToArray();
                if (reportsToShow.Length == 0)
                {
                    var empty = Stack(Icon("success", 38, Success), Txt(T("crashes.empty.title"), 17, true).MarginOf(0, 12));
                    reports.Children.Add(empty.Place(H.Center).MarginOf(0, 65));
                    return;
                }
                foreach (var item in reportsToShow)
                {
                    var frameRows = item.Items("frames").Select(frame => frame.Str("symbol"))
                        .Where(name => name.Length > 0).Select(x => ToolNote(x).MarginOf(8, 4, 8, 4));
                    var date = item.Field("occurredAt").Timestamp()?.LocalDateTime.ToString("g", LanguageCulture);
                    var stack = new Expander { Header = date ?? T("tools.unknown"), Content = Stack(frameRows.ToArray()) };
                    var slot = Stack();
                    reports.Children.Add(slot);
                    Section(slot, item.Str("processName"), ToolNote(item.Str("message")).MarginOf(13, 8, 13, 8), stack);
                }
            }
            void Receive(JsonElement message)
            {
                if (token.IsCancellationRequested) return;
                if (message.Str("type") == "observe.subscribed" || message.Str("type") == "observe.dropped")
                {
                    object query = applicationId == "" ? new { deviceId } : new { deviceId, applicationId };
                    var request = feed.BeginSnapshot();
                    Read("crashes/query", query, reply =>
                    {
                        if (feed.ApplySnapshot(request, reply)) Render();
                    });
                    return;
                }
                if (feed.ApplyEvent(message.Field("event").Field("crash"))) Render();
            }
            _ = Run(() => target.Api.ObserveAsync([new { topic = "crashes" }], Receive, token), token);
        }

        public void Network()
        {
            var controls = Slot();
            var events = new ObservableCollection<string>();
            var list = EventList(T("inspector.network"), events);
            form.Children.Add(list);
            FitList(list);
            string current = "";
            Watch("networkTraffic", state =>
            {
                var lifecycle = state.Str("lifecycle");
                var trafficId = ActiveTrafficId(state);
                var label = lifecycle switch
                {
                    "off" => "tools.off",
                    "starting" => "tools.starting",
                    "intercepting" => "tools.intercepting",
                    "reattach-required" => "tools.reattach",
                    "stopping" => "tools.stopping",
                    "failed" => "tools.failed",
                    _ => "tools.unknown"
                };
                if (lifecycle == "off")
                {
                    current = "";
                    detailLife?.Cancel();
                    events.Clear();
                    if (applicationId == "")
                        Section(controls, T("inspector.network"), Row(T(label), ActionButton("application.context.picker", shell.PickApp)));
                    else
                    {
                        var start = Send("tools.start", "network-traffic", () => new { deviceId, applicationId });
                        Section(controls, appName, ToolNote(T("tools.network_note")).MarginOf(12, 9, 12, 9), Row(T(label), start));
                    }
                    return;
                }
                var stop = Send("tools.stop", "network-traffic-stops", () => new { deviceId });
                stop.IsEnabled = CanChange && lifecycle is not ("starting" or "stopping");
                var rows = new List<UIElement>
                {
                    Row(T(label), stop),
                    Value(T("tools.connections"), Display(state, "openConnectionCount"))
                };
                if (state.Flag("requiresRelaunch")) rows.Add(ToolNote(T("tools.reopen")).MarginOf(12, 8, 12, 8));
                Section(controls, state.Str("applicationId"), rows.ToArray());
                if (trafficId == current) return;
                current = trafficId;
                var ct = DetailToken();
                events.Clear();
                if (trafficId.Length == 0) return;
                var open = new
                {
                    type = "network.events.open", requestId = Guid.NewGuid().ToString(), deviceId, trafficId,
                    clientKind = "desktop", clientInstanceId = target.Api.InstanceId
                };
                Follow("network-events", open, message =>
                {
                    if (NetworkLine(message.Field("event")) is { } line) Append(events, line);
                }, ct);
            });
        }

        void FitList(ListBox list, double bottom = 16)
        {
            void Resize()
            {
                if (list.IsLoaded && View.IsAncestorOf(list))
                    list.Height = Math.Max(130, View.ActualHeight - list.TranslatePoint(new Point(), View).Y - bottom);
            }
            list.Loaded += (_, _) => Resize();
            View.SizeChanged += (_, _) => Resize();
        }

        public void Performance()
        {
            var panel = Slot();
            var history = new CpuHistory();
            Watch("performance", data =>
            {
                var metrics = data.Field("metrics");
                var rows = new List<UIElement>();
                void Metric(JsonElement parent, string key, string label, string format = "N0", double divisor = 1)
                {
                    var metric = parent.Field(key);
                    if (metric.ValueKind != JsonValueKind.Number) return;
                    var amount = metric.GetDouble() / divisor;
                    rows.Add(Value(T(label), amount.ToString(format, LanguageCulture)));
                }
                if (history.Append(data))
                {
                    var peak = Math.Max(100, history.Samples.Max());
                    var graph = new System.Windows.Controls.Primitives.UniformGrid { Rows = 1, Columns = 30, Height = 104 };
                    Name(graph, T("tools.cpu"));
                    foreach (var sample in history.Samples)
                    {
                        var bar = Box(null, Accent, 2).Size(6, sample / peak * graph.Height).Place(H.Center, V.Bottom);
                        bar.ToolTip = sample.ToString("N1", LanguageCulture) + "%";
                        graph.Children.Add(bar);
                    }
                    rows.Add(graph.MarginOf(14, 12, 14, 12));
                }
                Metric(metrics, "cpuPercent", "tools.cpu", "N1");
                Metric(metrics, "residentMemoryBytes", "tools.resident", "N1", 1048576);
                Metric(metrics.Field("process"), "threadCount", "tools.threads");
                Metric(metrics.Field("frames"), "jankPercent", "tools.jank", "N1");
                Metric(metrics.Field("frames"), "droppedFrameCount", "tools.frames");
                Metric(metrics.Field("frames"), "p95Milliseconds", "tools.frame_time", "N2");
                Metric(metrics.Field("network"), "receivedBytesPerSecond", "tools.incoming");
                Metric(metrics.Field("network"), "sentBytesPerSecond", "tools.outgoing");
                Section(panel, data.Str("applicationId") is { Length: > 0 } name ? name : T("inspector.performance"), rows.ToArray());
            }, applicationId == "" ? null : new { applicationId });
        }
    }
}
