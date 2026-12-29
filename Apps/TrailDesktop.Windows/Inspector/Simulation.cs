using Microsoft.Win32;
using System.Globalization;
using System.Text.Json;

namespace TrailDesktop;

sealed partial class Shell
{
    internal static int SpeechLength(string text) => new StringInfo(text).LengthInTextElements;

    internal static JsonElement CameraSource(JsonElement observed, JsonElement described)
    {
        var runtime = observed.ValueKind == JsonValueKind.Object ? observed : described;
        return runtime.Field("activeSource") is { ValueKind: JsonValueKind.Object } active
            ? active : runtime.Field("pendingSource");
    }

    sealed partial class ToolPage
    {
        static TextBox Input(string key, int maxLength = 255)
        {
            var box = new TextBox { MaxLength = maxLength };
            Name(box, T(key));
            return box;
        }

        static bool Coordinate(string input, double limit, out double value)
            => (double.TryParse(input, NumberStyles.Float, LanguageCulture, out value)
                || double.TryParse(input, NumberStyles.Float, CultureInfo.InvariantCulture, out value))
                && Math.Abs(value) <= limit;

        public void Links()
        {
            var url = Input("deep_links.url", 8192);
            var label = Input("tools.link_name", 512);
            void Open(string address) => _ = Post("application-operations",
                new { deviceId, applicationId, operation = "open_url", url = address });
            var open = ActionButton("deep_links.open", () => Open(url.Text.Trim()), true);
            var save = Send("action.save", "saved-deep-links",
                () => new { applicationId, name = label.Text.Trim(), url = url.Text.Trim() },
                _ => { url.Clear(); label.Clear(); });
            void Validate()
            {
                open.IsEnabled = CanChange && Uri.TryCreate(url.Text.Trim(), UriKind.Absolute, out _);
                save.IsEnabled = open.IsEnabled && !string.IsNullOrWhiteSpace(label.Text);
            }
            url.TextChanged += (_, _) => Validate();
            label.TextChanged += (_, _) => Validate();
            url.KeyDown += (_, e) => { if (e.Key == Key.Enter && open.IsEnabled) Open(url.Text.Trim()); };
            Validate();
            Section(Slot(), appName, Stack(
                Txt(T("deep_links.url"), 13, true), url.MarginOf(0, 5, 0, 10),
                Txt(T("tools.link_name"), 13, true), label.MarginOf(0, 5, 0, 12),
                Line(save.MarginOf(0, 0, 8), open).Place(H.Right)).MarginOf(12, 12, 12, 12));
            var library = Slot();
            Watch("deepLinks", data =>
            {
                var rows = new List<UIElement>();
                foreach (var item in data.Items("links"))
                {
                    var linkId = item.Str("id");
                    var address = item.Str("url");
                    var name = item.Str("name");
                    var title = Stack(Txt(name, 14, true), Txt(address, 12, false, Muted).MarginOf(0, 3));
                    var launch = Btn(title, () => Open(address), address);
                    launch.HorizontalContentAlignment = H.Stretch;
                    launch.IsEnabled = CanChange;
                    Name(launch, T("deep_links.open") + " " + name);
                    var copy = Tool("copy", T("links.copy"), () => shell.Copy(address));
                    var remove = Tool("trash", T("action.delete"), () =>
                        _ = Post("saved-deep-link-deletions", new { applicationId, linkId }));
                    remove.IsEnabled = CanChange;
                    Name(remove, T("action.delete") + " " + name);
                    rows.Add(Pair(launch, Line(copy, remove)).MarginOf(4, 5, 6, 5));
                }
                if (rows.Count == 0) rows.Add(ToolNote(T("links.empty")).MarginOf(12, 12, 12, 12));
                Section(library, T("inspector.deep_links"), rows.ToArray());
            }, new { applicationId }, global: true);
        }

        void FileInput(string key, Action<string> select)
        {
            if (!CanChange) return;
            var dialog = new OpenFileDialog { Title = T(key), CheckFileExists = true };
            if (dialog.ShowDialog(shell.Window) == true && CanChange) select(dialog.FileName);
        }

        static string SourceLabel(string kind) => T(kind switch
        {
            "image" => "tools.image",
            "video" => "tools.video",
            "webcam" => "tools.webcam",
            "off" => "tools.off",
            "silence" => "tools.silence",
            "host" => "tools.host",
            "file" => "tools.audio",
            "speech" => "tools.speech",
            "unsupported" => "tools.unavailable",
            "failed" => "tools.failed",
            _ => "tools.pending"
        });

        static FrameworkElement SourcePicker(string[] kinds, string current, Action<string> change)
        {
            var icon = new ContentControl();
            void Update(string kind)
            {
                icon.Content = Icon(kind switch
                {
                    "image" => "image", "video" => "video", "webcam" => "webcam",
                    "silence" => "microphone-off", "host" => "microphone", "file" => "audio",
                    _ => "spoken-text"
                }, 18, AccentText);
            }
            Update(current);
            var picker = Choose(T("source"), kinds.Select(SourceLabel), Array.IndexOf(kinds, current), i =>
            {
                Update(kinds[i]);
                change(kinds[i]);
            }, 188);
            return Row(Line(icon, Txt(T("source")).MarginOf(8)), picker);
        }

        public void Camera()
        {
            var options = Slot();
            var health = Slot();
            var preview = Slot();
            var previewImage = new Image { MaxHeight = 270, Stretch = Stretch.Uniform };
            var previewBody = Stack();
            Name(previewImage, T("simulation.preview"));
            var capture = ActionButton("simulation.frame", () =>
            {
                var ct = DetailToken();
                _ = Run(async () =>
                {
                    var bytes = await target.Api.AssetAsync("/v0/camera-previews",
                        new { deviceId, maxWidth = 720, format = "png" }, ct);
                    ct.ThrowIfCancellationRequested();
                    using var stream = new MemoryStream(bytes);
                    var frame = new BitmapImage();
                    frame.BeginInit();
                    frame.CacheOption = BitmapCacheOption.OnLoad;
                    frame.DecodePixelWidth = 720;
                    frame.StreamSource = stream;
                    frame.EndInit();
                    frame.Freeze();
                    previewImage.Source = frame;
                    previewImage.Visibility = Visibility.Visible;
                }, ct);
            });
            previewBody.Children.Add(previewImage.MarginOf(10, 10, 10));
            previewBody.Children.Add(capture.Place(H.Center).MarginOf(10, 10, 10, 10));
            Section(preview, T("simulation.preview"), previewBody);
            preview.Visibility = Visibility.Collapsed;
            bool hasPreview = false, active = false;
            string lastSource = "";
            JsonElement observed = default;
            Action<JsonElement>? updateSelection = null;
            void UpdatePreview() => preview.Visibility = active && hasPreview ? Visibility.Visible : Visibility.Collapsed;
            Watch("camera", data =>
            {
                var runtime = data.Field("runtime");
                var state = runtime.Str("state");
                active = state == "active";
                observed = runtime;
                var current = CameraSource(observed, default);
                string fingerprint = current.ToString() + state;
                if (fingerprint != lastSource)
                {
                    lastSource = fingerprint;
                    updateSelection?.Invoke(current);
                    detailLife?.Cancel();
                    previewImage.Source = null;
                    previewImage.Visibility = Visibility.Collapsed;
                }
                var caption = SourceLabel(active ? current.Str("kind") : state);
                var clear = Send("tools.restore", "camera-clears", () => new { deviceId });
                clear.IsEnabled = CanChange && state != "off";
                Section(health, T("simulation.current"), Row(caption, clear));
                UpdatePreview();
            });
            if (applicationId == "") { RequireApp(); return; }
            Read("camera-descriptions", new { deviceId }, data =>
            {
                var description = data.Field("description");
                var supported = Values(description, "supportedSources").Where(k => k is "image" or "video" or "webcam").ToArray();
                var coldBoot = Values(description, "requiresColdBoot");
                if (supported.Length == 0) { Hint("tools.unavailable"); return; }
                var activeSource = CameraSource(observed, description.Field("runtime"));
                bool editing = false;
                var picker = Stack();
                string selected = activeSource.Str("kind");
                if (!supported.Contains(selected)) selected = supported.FirstOrDefault(k => !coldBoot.Contains(k)) ?? supported[0];
                hasPreview = description.Str("previewOrigin") != "";
                UpdatePreview();
                var editor = Stack();
                var webcams = Stack();
                string? webcamId = null;
                Button? apply = null;
                JsonElement[] cameras = [];
                void UpdateCameras()
                {
                    webcams.Children.Clear();
                    int index = Array.FindIndex(cameras, c => c.Str("id") == (webcamId ?? activeSource.Str("webcamId")));
                    webcamId = cameras.Length > 0 ? cameras[Math.Max(index, 0)].Str("id") : null;
                    if (selected == "webcam" && apply != null) apply.IsEnabled = CanChange && webcamId != null;
                    if (cameras.Length == 0) webcams.Children.Add(ToolNote(T("tools.no_webcam")).MarginOf(12, 9, 12, 9));
                    else webcams.Children.Add(Row(T("inspector.camera"), Choose(T("inspector.camera"), cameras.Select(c => c.Str("name")),
                        Math.Max(index, 0), i => { editing = true; webcamId = cameras[i].Str("id"); })));
                }
                if (supported.Contains("webcam") && !coldBoot.Contains("webcam"))
                {
                    Watch("hostCameras", hosts =>
                    {
                        cameras = hosts.Field("catalog").Items("devices").Where(c => c.Flag("supported")).ToArray();
                        UpdateCameras();
                    });
                }
                void Edit(string kind)
                {
                    selected = kind;
                    editor.Children.Clear();
                    webcams.Visibility = kind == "webcam" ? Visibility.Visible : Visibility.Collapsed;
                    apply = null;
                    if (coldBoot.Contains(kind))
                    {
                        editor.Children.Add(ToolNote(T("tools.requires_restart")).MarginOf(12, 9, 12, 9));
                        return;
                    }
                    var existing = activeSource.Str("kind") == kind ? activeSource : default;
                    string path = existing.Str("path");
                    bool cover = existing.Str("fit") == "cover";
                    bool mirror = existing.Field("mirror").ValueKind == JsonValueKind.Undefined ? kind == "webcam" : existing.Flag("mirror");
                    var canMirror = description.Field("mirrorSources").ValueKind == JsonValueKind.Undefined
                        || Values(description, "mirrorSources").Contains(kind);
                    var submit = ActionButton("apply", () =>
                    {
                        var source = new Dictionary<string, object> { ["kind"] = kind, ["fit"] = cover ? "cover" : "contain" };
                        if (canMirror) source["mirror"] = mirror;
                        if (kind == "webcam") source["webcamId"] = webcamId!;
                        else source["path"] = path;
                        _ = Post("camera-sources", new { deviceId, applicationId, source }, reply =>
                        {
                            var report = reply.Field("report");
                            if (report.Str("disposition") is not ("committed" or "unchanged")) return;
                            editing = false;
                            updateSelection?.Invoke(CameraSource(report.Field("current"), default));
                        });
                    }, true);
                    apply = submit;
                    submit.IsEnabled = CanChange && (kind == "webcam" ? webcamId != null : path.Length > 0);
                    if (kind != "webcam")
                    {
                        var title = Txt(path.Length > 0 ? System.IO.Path.GetFileName(path) : T("simulation.file"));
                        var choose = ActionButton("tools.choose_file", () => FileInput(kind == "image" ? "tools.image" : "tools.video", file =>
                        {
                            path = file;
                            title.Text = System.IO.Path.GetFileName(file);
                            editing = true;
                            submit.IsEnabled = CanChange;
                        }));
                        choose.IsEnabled = CanChange;
                        editor.Children.Add(Row(title, choose));
                    }
                    if (Values(description, "fitSources").Contains(kind))
                        editor.Children.Add(Row(T("simulation.fit"), Choose(T("simulation.fit"),
                            [T("simulation.contain"), T("simulation.cover")], cover ? 1 : 0, i => { editing = true; cover = i == 1; })));
                    if (canMirror)
                        editor.Children.Add(Row(T("simulation.mirror"), Switch(T("simulation.mirror"), mirror, value => { editing = true; mirror = value; })));
                    editor.Children.Add(submit.Place(H.Right).MarginOf(9, 6, 9, 9));
                }
                void RenderSelection()
                {
                    picker.Children.Clear();
                    picker.Children.Add(SourcePicker(supported, selected, kind => { editing = true; Edit(kind); }));
                    Edit(selected);
                }
                updateSelection = next =>
                {
                    if (editing || !supported.Contains(next.Str("kind"))) return;
                    activeSource = next;
                    selected = next.Str("kind");
                    if (selected == "webcam" && !coldBoot.Contains(selected))
                    {
                        webcamId = next.Str("webcamId");
                        UpdateCameras();
                    }
                    RenderSelection();
                };
                Section(options, appName, picker, webcams, editor);
                RenderSelection();
            });
        }

        public void Microphone()
        {
            var controls = Slot();
            var health = Slot();
            var recent = Slot();
            var meter = new ProgressBar { Minimum = 0, Maximum = 1, Height = 6 };
            Name(meter, T("tools.level"));
            var sourceCaption = Txt("");
            var off = Send("tools.restore", "microphone-sources", () => new { deviceId, source = "off" });
            Section(health, T("simulation.current"), Row(sourceCaption, off), meter.MarginOf(12, 12, 12, 12));
            var text = Input("tools.speech", 0);
            text.TextWrapping = TextWrapping.Wrap;
            text.AcceptsReturn = true;
            text.VerticalScrollBarVisibility = ScrollBarVisibility.Auto;
            text.Height = 81;
            var count = Txt("", 12, false, Muted);
            Button? speechApply = null;
            void ValidateSpeech()
            {
                int length = SpeechLength(text.Text);
                count.Text = $"{length}/256";
                if (speechApply != null) speechApply.IsEnabled = CanChange && length <= 256 && !string.IsNullOrWhiteSpace(text.Text);
            }
            text.TextChanged += (_, _) => ValidateSpeech();
            string lastOptions = "", lastHistory = "", selected = "", path = "", language = "", input = "";
            bool loop = false;
            StackPanel body = Stack();
            MediaPlayer? player = null;
            void Stop()
            {
                var old = player;
                player = null;
                old?.Close();
            }
            View.Unloaded += (_, _) => Stop();
            Watch("microphone", data =>
            {
                var current = data.Str("source");
                var sources = Values(data, "supportedSources").Where(k => k is "silence" or "host" or "file" or "speech").ToArray();
                sourceCaption.Text = SourceLabel(data.Flag("pending") ? "pending" : current);
                off.IsEnabled = CanChange && current is not ("off" or "unsupported");
                meter.Visibility = Visibility.Collapsed;
                if (data.Field("level") is { ValueKind: JsonValueKind.Number } value)
                {
                    meter.Visibility = Visibility.Visible;
                    meter.Value = value.GetDouble();
                }

                string historyKey = data.Field("history").ToString();
                if (lastHistory != historyKey)
                {
                    lastHistory = historyKey;
                    var rows = new List<UIElement>();
                    foreach (var entry in data.Items("history").Reverse().Where(e => e.Str("kind") == "selected"
                        && e.Str("source") is "speech" or "file").Take(5))
                    {
                        bool speech = entry.Str("source") == "speech";
                        var label = entry.Str(speech ? "text" : "fileName");
                        if (label.Length == 0) continue;
                        string time = "";
                        if (entry.Field("timestamp") is { ValueKind: JsonValueKind.Number } timestamp
                            && timestamp.TryGetDouble(out var seconds) && seconds is >= -62135596800 and < 253402300800)
                            time = DateTimeOffset.FromUnixTimeSeconds((long)seconds).ToLocalTime().ToString("g", LanguageCulture);
                        var row = new DockPanel();
                        row.Children.Add(Icon(speech ? "spoken-text" : "audio", 18, Muted).MarginOf(0, 0, 12));
                        row.Children.Add(Stack(Txt(label), Txt(time, 12, false, Muted)));
                        rows.Add(row.MarginOf(13, 9, 13, 9));
                    }
                    recent.Children.Clear();
                    if (rows.Count > 0) Section(recent, T("simulation.recent"), rows.ToArray());
                }

                // Meter readings must not reconstruct the editor while a person is typing.
                string options = string.Join(",", sources) + "|" + data.Field("inputs") + "|" + data.Str("defaultInput");
                if (lastOptions == options) return;
                Stop();
                lastOptions = options;
                body.Children.Clear();
                body = Stack();
                controls.Children.Clear();
                if (sources.Length == 0)
                {
                    controls.Children.Add(ToolNote(T("tools.unavailable")).MarginOf(0, 16));
                    return;
                }
                if (applicationId.Length == 0)
                {
                    controls.Children.Add(ActionButton("application.context.picker", shell.PickApp).MarginOf(0, 16));
                    return;
                }
                if (!sources.Contains(selected))
                {
                    selected = sources.Contains(current) ? current : sources.Contains("speech") ? "speech" : sources[0];
                    var existing = data.Field("selection");
                    if (existing.Str("applicationId") == applicationId)
                    {
                        text.Text = existing.Str("text");
                        path = existing.Str("path");
                        loop = existing.Flag("loop");
                        language = existing.Str("language");
                        input = existing.Str("input");
                    }
                }
                var inputs = data.Items("inputs").ToArray();
                void Edit(string kind)
                {
                    Stop();
                    selected = kind;
                    body.Children.Clear();
                    speechApply = null;
                    var apply = ActionButton("apply", () =>
                    {
                        var request = new Dictionary<string, object>
                        {
                            ["deviceId"] = deviceId, ["applicationId"] = applicationId, ["source"] = kind
                        };
                        if (kind == "speech")
                        {
                            request["text"] = text.Text;
                            if (language.Length > 0) request["language"] = language;
                        }
                        if (kind == "file") { request["path"] = path; request["loop"] = loop; }
                        if (kind == "host" && input.Length > 0) request["input"] = input;
                        _ = Post("microphone-sources", request);
                    }, true);
                    apply.IsEnabled = CanChange;
                    if (kind == "speech")
                    {
                        count.Place(H.Right);
                        body.Children.Add(text.MarginOf(12, 12, 12, 3));
                        body.Children.Add(count.MarginOf(12, 0, 12, 2));
                        var languages = new[] { "", "en-US", "pt-BR", "zh-CN", language }.Distinct().ToArray();
                        string Caption(string code) => code switch
                        {
                            "" => T("simulation.default"),
                            "en-US" or "pt-BR" or "zh-CN" => CultureInfo.GetCultureInfo(code).NativeName,
                            _ => code
                        };
                        body.Children.Add(Row(T("simulation.language"), Choose(T("simulation.language"),
                            languages.Select(Caption), Array.IndexOf(languages, language), i => language = languages[i])));
                        speechApply = apply;
                        ValidateSpeech();
                    }
                    if (kind == "file")
                    {
                        bool IsLocalAudio(string file) => System.IO.Path.IsPathFullyQualified(file) &&
                            Uri.TryCreate(file, UriKind.Absolute, out var uri) && uri.IsFile && !uri.IsUnc;
                        var title = Txt(path.Length > 0 ? System.IO.Path.GetFileName(path) : T("simulation.file"));
                        Button listen = null!;
                        void Halt()
                        {
                            Stop();
                            listen.Content = Icon("play");
                            Name(listen, T("simulation.listen"));
                            listen.ToolTip = T("simulation.listen");
                        }
                        listen = Tool("play", T("simulation.listen"), () =>
                        {
                            if (player != null) { Halt(); return; }
                            var sound = new MediaPlayer();
                            player = sound;
                            sound.MediaEnded += (_, _) => { if (player == sound) Halt(); };
                            sound.MediaFailed += (_, error) =>
                            {
                                if (player != sound) return;
                                System.Diagnostics.Debug.WriteLine($"Audio preview failed: {error.ErrorException.GetType().Name}");
                                Halt();
                                Message(T("simulation.audio_error"));
                            };
                            sound.Open(new Uri(path, UriKind.Absolute));
                            sound.Play();
                            listen.Content = Icon("stop");
                            Name(listen, T("simulation.stop"));
                            listen.ToolTip = T("simulation.stop");
                        });
                        listen.IsEnabled = IsLocalAudio(path);
                        var choose = ActionButton("tools.choose_file", () => FileInput("tools.audio", file =>
                        {
                            Halt();
                            path = file;
                            title.Text = System.IO.Path.GetFileName(file);
                            apply.IsEnabled = CanChange;
                            listen.IsEnabled = IsLocalAudio(path);
                        }));
                        apply.IsEnabled = CanChange && path.Length > 0;
                        choose.IsEnabled = CanChange;
                        body.Children.Add(Row(title, Line(listen, choose)));
                        body.Children.Add(Row(T("simulation.repeat"), Switch(T("simulation.repeat"), loop, value => loop = value)));
                    }
                    if (kind == "host")
                    {
                        if (!inputs.Any(i => i.Str("id") == input)) input = "";
                        if (inputs.Length > 0)
                        {
                            var names = inputs.Select(i => i.Str("name")).Prepend(T("simulation.default"));
                            body.Children.Add(Row(T("simulation.input"), Choose(T("simulation.input"), names,
                                Array.FindIndex(inputs, x => x.Str("id") == input) + 1, i => input = i == 0 ? "" : inputs[i-1].Str("id"))));
                        }
                    }
                    body.Children.Add(apply.Place(H.Right).MarginOf(9, 7, 9, 9));
                }
                Section(controls, appName, SourcePicker(sources, selected, Edit), body);
                Edit(selected);
            });
        }

    }
}
