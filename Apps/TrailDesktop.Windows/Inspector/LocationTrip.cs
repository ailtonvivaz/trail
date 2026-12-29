namespace TrailDesktop;

sealed partial class Shell
{
    sealed partial class ToolPage
    {
        sealed partial class LocationPanel
        {
            static readonly string[] modes = ["walk", "run", "bike", "car"];
            ProgressBar progress = new() { Height = 5, Maximum = 1 };
            TextBlock remaining = Txt("", 13, false, Muted);
            string stateKey = "";

            static string SymbolFor(string travel) => travel == "car" ? "drive" : travel;

            Button ModeButton(bool active = false)
            {
                string selected = active ? trip.Status.Str("mode") : mode;
                if (!modes.Contains(selected)) selected = "walk";
                var label = T("geo.mode") + " · " + T("geo." + selected);
                var picker = Btn(Line(Icon(SymbolFor(selected), 19), Icon("chevron-down", 12).MarginOf(6)), () => { }, label);
                picker.IsEnabled = page.CanChange;
                picker.Click += (_, _) => Drop(picker, MenuOf(modes.Select(m =>
                    Option(T("geo." + m), SymbolFor(m), () =>
                    {
                        if (active) Control("configure", m);
                        else { mode = m; ShowSelection(); }
                    }, selected == m)).ToArray()));
                return picker;
            }

            void StartTrip(MapPlace place)
            {
                if (Position == null) { page.Message(T("geo.originUnknown")); return; }
                _ = page.Post("location-trips", new { deviceId = DeviceId, destination = new { place = place.Payload() }, mode },
                    _ => ResetSelection(), confirm: true);
            }

            void Control(string action, string? newMode = null)
            {
                var payload = new Dictionary<string, object> { ["deviceId"] = DeviceId, ["action"] = action };
                if (newMode != null) payload["mode"] = newMode;
                _ = page.Post("location-trip-controls", payload);
            }

            void UpdateTrip(JsonElement status)
            {
                long oldRevision = trip.Revision;
                bool active = trip.Active;
                trip.Update(status);
                if (trip.Active && modes.Contains(status.Str("mode")) && selection == null) mode = status.Str("mode");
                if (!editing) Write(Position);
                if (oldRevision != trip.Revision && trip.Revision > 0 && selection == null)
                {
                    overview = false;
                    following = true;
                    zoom = mode == "car" ? 17 : 18;
                }
                if (active && !trip.Active && selection == null && !overview) following = true;
                if (overview && trip.Road.Length > 1 && oldRevision != trip.Revision) FitRoad();
                else if (following && drag == null && Position is { } current)
                {
                    center = current;
                    Draw();
                }
                else Draw();
                ShowState();
            }

            static string Unit(string key, double n, string format = "0") =>
                string.Format(LanguageCulture, T("geo." + key), n.ToString(format, LanguageCulture));

            void ShowState()
            {
                var phase = trip.Phase;
                var point = Position;
                string name = trip.Destination?.Name ?? "";
                var key = $"{phase}|{name}|{trip.Status.Str("mode")}|{trip.Status.Str("failureReason")}";
                if (trip.Active)
                {
                    bool routing = phase == "routing", paused = phase == "paused";
                    double meters = trip.Number("remainingMeters");
                    double seconds = trip.Number("remainingSeconds");
                    var distance = meters < 1000 ? Unit("m", meters) : Unit("km", meters / 1000, "0.#");
                    var eta = seconds < 60 ? Unit("seconds", Math.Ceiling(seconds)) : Unit("minutes", Math.Ceiling(seconds / 60));
                    if (key != stateKey)
                    {
                        progress = new ProgressBar { Height = 5, Maximum = 1 };
                        remaining = Txt("", 13, false, Muted);
                    }
                    remaining.Text = routing ? T("geo.routing") : distance + " · " + (paused ? T("geo.paused") : eta);
                    progress.IsIndeterminate = routing;
                    progress.Value = Math.Clamp(trip.Number("fractionCompleted"), 0, 1);
                    if (key == stateKey) return;
                    stateKey = key;
                    state.Children.Clear();
                    var title = Txt(name.Length == 0 ? T("geo.going") : string.Format(T("geo.destination"), name), 15, true);
                    title.ToolTip = name.Length > 0 ? name : title.Text;
                    var pause = Tool(paused ? "play" : "pause", T(paused ? "geo.resume" : "geo.pause"),
                        () => Control(paused ? "resume" : "pause"));
                    var end = Tool("stop", T("geo.stop"), () => Control("stop"));
                    var buttons = Line(ModeButton(true), pause, end);
                    buttons.IsEnabled = !routing && page.CanChange;
                    var bottom = Pair(remaining, buttons);
                    state.Children.Add(Card(Stack(title, progress.MarginOf(0, 10, 0, 3), bottom).MarginOf(12, 10, 6, 4)));
                    return;
                }
                stateKey = "";
                state.Children.Clear();
                string heading = appliedName.Length > 0 ? appliedName : T("geo.current");
                string detail = point is { } p ? Coordinates(p) : T("tools.actual_location");
                if (phase == "completed" && point != null && trip.Road.Length > 0) heading = T("geo.arrived");
                if (phase == "stopped" && point != null && trip.Road.Length > 0) heading = T("geo.stopped");
                var clear = page.Send("geo.restore", "locations/clear", () => new { deviceId = DeviceId }, _ => ResetSelection());
                clear.Visibility = canRestore && point != null ? Visibility.Visible : Visibility.Collapsed;
                state.Children.Add(Card(Pair(Label(heading, detail), clear).MarginOf(12, 9, 9, 9)));
                if (phase == "failed")
                    state.Children.Add(ToolNote(LabelOrDefault("geo." + trip.Status.Str("failureReason"), "geo.device")).MarginOf(0, 6));
            }
        }
    }
}
