namespace TrailDesktop;

sealed partial class Shell
{
    sealed partial class ToolPage
    {
        sealed partial class LocationPanel
        {
            readonly StackPanel state = Stack(), results = Stack(), choice = Stack(), saved = Stack();
            readonly TextBox query = Input("geo.search", 256);
            readonly TextBox latitude = Input("tools.latitude", 24), longitude = Input("tools.longitude", 24);
            readonly TripReading trip = new();
            MapPlace[] places = [];
            MapPlace? selection;
            GeoPoint? applied;
            GeoPoint? Position => trip.Active ? trip.Position ?? applied : applied;
            string appliedName = "", mode = "walk";
            bool editing, writing, canRestore;
            int searchId;
            MapPlace[] matches = [];
            bool searching;
            Button? searchButton;
            string DeviceId => page.deviceId;

            public void Show()
            {
                MakeMap();
                var form = page.form;
                form.Children.Add(state.MarginOf(0, 12));
                form.Children.Add(SearchField().MarginOf(0, 10, 0, 8));
                form.Children.Add(results);
                form.Children.Add(Card(map));
                form.Children.Add(Txt(T("geo.search_notice"), 12, false, Muted).MarginOf(0, 5));
                form.Children.Add(choice);
                form.Children.Add(saved);
                AddCoordinates();
                if (page.CanChange)
                    page.Read("tool-capabilities", new { deviceId = DeviceId }, reply =>
                    {
                        canRestore = GeoPoint.CanRestore(reply);
                        ShowState();
                    });
                page.Watch("locationPlaces", value =>
                {
                    places = value.Items("places").Select(MapPlace.Read).OfType<MapPlace>().ToArray();
                    ShowPlaces();
                    if (matches.Length != 0) DrawResults();
                    ShowSelection();
                }, global: true);
                page.Watch("location", value =>
                {
                    applied = value.Str("state") == "set" ? GeoPoint.Read(value) : null;
                    appliedName = value.Field("place").Str("name");
                    if (!editing && !trip.Active) Write(applied);
                    if (applied == null && !trip.Active) overview = false;
                    if (following && !trip.Active && applied != null && drag == null) Follow();
                    else Draw();
                    ShowState();
                });
                page.Watch("locationTrip", UpdateTrip);
                page.Watch("locationTripPath", value =>
                {
                    trip.UpdatePath(value);
                    if (overview && trip.Road.Length > 1) FitRoad();
                    else Draw();
                });
            }

            FrameworkElement SearchField()
            {
                var hint = Txt(T("geo.search"), 13, false, Muted).MarginOf(10, 0, 35);
                hint.IsHitTestVisible = false;
                var clear = Tool("close", T("geo.clear"), () => query.Clear()).Place(H.Right);
                clear.Visibility = Visibility.Collapsed;
                var button = searchButton = Tool("search", T("search"), Search);
                button.IsEnabled = false;
                query.Height = 36;
                query.Padding = new Thickness(8, 0, 36, 0);
                query.VerticalContentAlignment = V.Center;
                query.TextChanged += (_, _) =>
                {
                    searchId++;
                    matches = [];
                    results.Children.Clear();
                    bool empty = query.Text.Length == 0;
                    button.IsEnabled = !searching && !string.IsNullOrWhiteSpace(query.Text);
                    clear.Visibility = empty ? Visibility.Collapsed : Visibility.Visible;
                    hint.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
                };
                query.KeyDown += (_, e) =>
                {
                    if (e.Key == Key.Enter && button.IsEnabled) { Search(); e.Handled = true; }
                    else if (e.Key == Key.Escape) { query.Clear(); e.Handled = true; }
                };
                return Pair(Layers(query, hint, clear), button);
            }

            async void Search()
            {
                var text = query.Text.Trim();
                if (searching || text.Length == 0 || page.token.IsCancellationRequested) return;
                var pair = text.Split(text.Contains(';') ? ';' : ',', StringSplitOptions.TrimEntries);
                if (pair.Length == 2 && Coordinate(pair[0], double.MaxValue, out _) && Coordinate(pair[1], double.MaxValue, out _))
                {
                    if (Coordinate(pair[0], 90, out var lat) && Coordinate(pair[1], 180, out var lon))
                        Select(new(new(lat, lon), T("geo.point")));
                    else page.Message(T("tools.invalid_coordinates"));
                    return;
                }
                int id = ++searchId;
                page.Message("");
                searching = true;
                searchButton!.IsEnabled = false;
                matches = [];
                results.Children.Clear();
                results.Children.Add(ToolNote(T("tools.pending")).MarginOf(0, 4, 0, 10));
                try
                {
                    var reply = await page.target.Api.PostAsync("/v0/location-searches", new { deviceId = DeviceId, query = text }, page.token);
                    if (page.token.IsCancellationRequested || id != searchId) return;
                    matches = reply.Items("places").Select(MapPlace.Read).OfType<MapPlace>().ToArray();
                    DrawResults();
                }
                catch (OperationCanceledException) when (page.token.IsCancellationRequested)
                {
                    System.Diagnostics.Debug.WriteLine("Place search closed.");
                }
                catch (Exception error)
                {
                    if (id == searchId && !page.token.IsCancellationRequested)
                    {
                        results.Children.Clear();
                        page.Message(error is TrailException { Reason: "location_geo_unavailable" }
                            ? T("geo.geoUnavailable") : ErrorText(error));
                    }
                    else System.Diagnostics.Debug.WriteLine("Obsolete place search: " + error.GetType().Name);
                }
                finally
                {
                    searching = false;
                    searchButton.IsEnabled = !string.IsNullOrWhiteSpace(query.Text);
                }
            }

            void DrawResults()
            {
                results.Children.Clear();
                results.Children.Add(matches.Length == 0 ? ToolNote(T("geo.none")).MarginOf(0, 0, 0, 10) :
                    Card(matches.Select(PlaceRow).ToArray()).MarginOf(0, 0, 0, 10));
            }

            static string Coordinates(GeoPoint point) =>
                string.Format(LanguageCulture, "{0:0.######} · {1:0.######}", point.Lat, point.Lon);

            static FrameworkElement Label(string title, string detail)
            {
                var label = Stack(Txt(title, 14, true), Txt(detail, 12, false, Muted).MarginOf(0, 2));
                label.ToolTip = title + Environment.NewLine + detail;
                return label.Place(H.Stretch);
            }

            FrameworkElement PlaceRow(MapPlace place)
            {
                string detail = place.Detail.Length == 0 ? Coordinates(place.Point) : place.Detail;
                var content = Label(place.Name, detail);
                var select = Btn(content, () => Select(place), place.Name);
                select.HorizontalContentAlignment = H.Stretch;
                select.MinHeight = 50;
                var buttons = Line(PinButton(place));
                if (place.Id.Length > 0)
                {
                    var remove = Tool("trash", T("geo.remove"), () =>
                        _ = page.Post("location-place-deletions", new { id = place.Id }));
                    remove.IsEnabled = page.CanChange;
                    buttons.Children.Add(remove);
                }
                return Pair(select, buttons.Place(H.Right)).MarginOf(2, 0, 5);
            }

            Button PinButton(MapPlace place)
            {
                var existing = places.FirstOrDefault(p => (place.Id.Length > 0 && p.Id == place.Id) ||
                    (p.PlaceId.Length > 0 && p.PlaceId == place.PlaceId) || p.Point == place.Point);
                bool pinned = existing?.Pinned == true;
                var button = Tool(pinned ? "pin-fill" : "pin", T(pinned ? "geo.unpin" : "geo.pin"), () =>
                {
                    if (existing == null) _ = page.Post("location-places", place.Pin(DateTimeOffset.UtcNow));
                    else _ = page.Post("location-place-pins", new { id = existing.Id, pinned = !pinned });
                });
                button.IsEnabled = page.CanChange;
                return button;
            }

            void ShowPlaces()
            {
                saved.Children.Clear();
                foreach (bool pinned in new[] { true, false })
                {
                    var rows = places.Where(p => p.Pinned == pinned).Select(PlaceRow).ToArray();
                    if (rows.Length == 0) continue;
                    var group = Stack();
                    Section(group, T(pinned ? "geo.pinned" : "geo.recent"), rows);
                    saved.Children.Add(group);
                }
            }

            void Select(MapPlace place)
            {
                page.Message("");
                query.Clear();
                results.Children.Clear();
                selection = place;
                editing = true;
                Write(place.Point);
                CenterOn(place.Point);
                ShowSelection();
            }

            void ResetSelection()
            {
                editing = false;
                selection = null;
                choice.Children.Clear();
                Write(Position);
                Follow();
            }

            void ShowSelection()
            {
                choice.Children.Clear();
                if (selection is not { } place) return;
                var heading = Label(place.Name, place.Detail.Length == 0 ? Coordinates(place.Point) : place.Detail);
                var cancel = Tool("close", T("geo.cancel"), ResetSelection);
                var go = ActionButton("geo.go", () => StartTrip(place), true);
                var teleport = ActionButton("geo.teleport", () => Apply(place.Point, place));
                go.IsEnabled = teleport.IsEnabled = page.CanChange;
                var actions = Pair(teleport.Place(H.Left), Line(ModeButton(), go.MarginOf(4)));
                choice.Children.Add(Card(Stack(Pair(heading, Line(PinButton(place), cancel)), actions.MarginOf(0, 9))
                    .MarginOf(12, 9, 8, 10)).MarginOf(0, 10));
            }

            void Apply(GeoPoint point, MapPlace? place)
            {
                var payload = new Dictionary<string, object> { ["deviceId"] = DeviceId,
                    ["latitude"] = point.Lat, ["longitude"] = point.Lon };
                if (place != null) payload["place"] = place.Payload();
                _ = page.Post("locations", payload, _ => ResetSelection());
            }

            void Write(GeoPoint? point)
            {
                writing = true;
                latitude.Text = point?.Lat.ToString("0.######", LanguageCulture) ?? "";
                longitude.Text = point?.Lon.ToString("0.######", LanguageCulture) ?? "";
                writing = false;
            }

            void AddCoordinates()
            {
                void Edited(object sender, TextChangedEventArgs args)
                {
                    if (writing) return;
                    editing = true;
                    selection = null;
                    choice.Children.Clear();
                    Draw();
                }
                latitude.TextChanged += Edited;
                longitude.TextChanged += Edited;
                void Submit(bool apply)
                {
                    if (!Coordinate(latitude.Text, 90, out var a) || !Coordinate(longitude.Text, 180, out var b))
                    {
                        page.Message(T("tools.invalid_coordinates"));
                        return;
                    }
                    if (apply) Apply(new(a, b), selection);
                    else Select(new(new(a, b), T("geo.point")));
                }
                var apply = ActionButton("apply", () => Submit(true), true);
                apply.IsEnabled = page.CanChange;
                Section(page.Slot(), T("tools.coordinates"),
                    Row(T("tools.latitude"), latitude.Size(176, 32)), Row(T("tools.longitude"), longitude.Size(176, 32)),
                    Row(ActionButton("geo.choose", () => Submit(false)).Place(H.Left), apply));
            }
        }
    }
}
