namespace TrailDesktop;

sealed partial class Shell
{
    void Navigation(bool drawer = false)
    {
        nav.Children.Clear();
        var compact = Compact && !drawer;
        var header = new StackPanel();
        var footer = new StackPanel();
        if (!compact)
        {
            search = new TextBox { Text = query, Height = 32, VerticalContentAlignment = V.Center, Padding = new Thickness(8, 0, 30, 0) };
            Name(search, T("search"));
            var hint = Txt(T("search"), 14, false, Muted).MarginOf(10);
            hint.IsHitTestVisible = false;
            hint.Visibility = query.Length > 0 ? Visibility.Hidden : Visibility.Visible;
            var glass = Icon("search", 16, Muted).Place(H.Right).MarginOf(0, 0, 9);
            glass.IsHitTestVisible = false;
            var field = search;
            void UpdateGlass() => glass.Visibility = field.IsKeyboardFocusWithin || field.Text.Length != 0
                ? Visibility.Collapsed : Visibility.Visible;
            field.IsKeyboardFocusWithinChanged += (_, _) => UpdateGlass();
            UpdateGlass();
            field.TextChanged += (_, _) =>
            {
                query = field.Text;
                UpdateGlass();
                hint.Visibility = query.Length > 0 ? Visibility.Hidden : Visibility.Visible;
                Devices(false);
            };
            var filters = Tool("filter", T("sidebar.filter_help"), () => { });
            filters.Click += (_, _) => Drop(filters, FilterMenu());
            if (filter != 0) filters.Fill(Hover);
            header.Children.Add(Pair(Layers(search, hint, glass), filters.MarginOf(4)).MarginOf(16, 0, 6, 5));
        }
        else header.Children.Add(Tool("search", T("search"), () => { ToggleNav(); search.Focus(); }).Place(H.Center));
        Button Entry(string id, string key, Action act)
        {
            var title = T(key);
            var b = Btn(compact ? Icon(id) : Line(Icon(id), Txt(title).MarginOf(14)), act, title);
            b.Height = 40; b.Padding = new Thickness(12, 0, 12, 0);
            b.HorizontalContentAlignment = compact ? H.Center : H.Left;
            return b.MarginOf(4, 0, 4);
        }
        var captures=Entry("captures","captures.title",ShowCaptures);
        if(inLibrary)captures.Fill(Hover);
        var slot=Layers(captures);
        if(inLibrary){var marker=Pill(true).MarginOf(4);marker.IsHitTestVisible=false;slot.Children.Add(marker);}
        header.Children.Add(slot);
        header.Children.Add(Entry("scenario", "command.open_scenario", OpenScenario));
        header.Children.Add(Entry("add", "sidebar.add_device", NewDevice));
        var notices = SidebarFooter(compact);
        footer.Children.Add(notices);
        footer.Children.Add(Rule());
        footer.Children.Add(Entry("settings", "accessibility.lens.settings", Settings));
        var list = new ScrollViewer { HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        var p = new DockPanel();
        // Keep at least one device and the fixed Settings entry within reach.
        p.SizeChanged += (_, _) => notices.MaxHeight = Math.Max(88, p.ActualHeight - header.ActualHeight - 132);
        DockPanel.SetDock(footer, Dock.Bottom); p.Children.Add(footer);
        DockPanel.SetDock(header, Dock.Top); p.Children.Add(header);
        p.Children.Add(list); nav.Children.Add(p);
        deviceList = new StackPanel();
        list.Content = deviceList; Devices(compact);
    }

    IEnumerable<Device> Matches() => devices.Where(d => (filter == 0 || d.Android == (filter == 1)) &&
        (d.Name + " " + d.OS).Contains(query.Trim(), StringComparison.CurrentCultureIgnoreCase));

    ContextMenu FilterMenu() => MenuOf(new[] { "device.filter.all", "device.filter.android", "device.filter.ios" }
        .Select((key, i) => Option(T(key), null, () => { filter = i; Dismiss(); Refresh(); }, filter == i)).ToArray());

    void Devices(bool compact)
    {
        deviceList.Children.Clear();
        foreach (bool available in new[] { true, false })
        {
            var visible = Matches().Where(x => x.Available == available).ToArray();
            if (visible.Length == 0) continue;
            deviceList.Children.Add(compact ? Rule().MarginOf(10, 8, 10, 8) :
                Txt(T(available ? "sidebar.available" : "sidebar.unavailable"), 14, true).MarginOf(16, 13, 8, 10));
            foreach (var d in visible)
            {
                var disc = Box(Icon(d.Glyph, 19, Ink, d.On), d.On ? "ControlSolidFillColorDefaultBrush" : Hover, 17, d.On ? Edge : null).Size(34, 34);
                if (!d.On) disc.Opacity = .52;
                var text = Stack(Txt(d.Name), Txt(d.OS, 12, false, Muted).MarginOf(0, 2));
                text.VerticalAlignment = V.Center;
                var row = new DockPanel(); DockPanel.SetDock(disc, Dock.Left); row.Children.Add(disc);
                if (!compact)
                {
                    if (d.Occupied)
                    {
                        var user = Icon("person-using", 16, Muted).MarginOf(8, 0, 2);
                        user.ToolTip = T("device.display_state.in_use_by_other_trail");
                        DockPanel.SetDock(user, Dock.Right); row.Children.Add(user);
                    }
                    else if (d.Link != "")
                    {
                        var link = Icon(d.Link, 16, Muted).MarginOf(8, 0, 2);
                        DockPanel.SetDock(link, Dock.Right); row.Children.Add(link);
                    }
                    row.Children.Add(text.MarginOf(11));
                }
                if (!available) row.Opacity = .5;
                var b = Btn(row, () => Select(d), d.Name + " · " + d.OS);
                if (d == device && !inLibrary) b.Fill(Hover);
                b.Height = compact ? 46 : 52; b.HorizontalContentAlignment = H.Stretch;
                b.Padding = new Thickness(9, 0, 12, 0);
                b.ContextMenu = new ContextMenu();
                b.ContextMenuOpening += (_, e) =>
                {
                    e.Handled = true;
                    var m = DeviceMenu(d);
                    m.PlacementTarget = b; m.IsOpen = true;
                };
                b.MarginOf(4, 1, 4, 1);
                var g = Layers(b);
                if (d == device && !inLibrary) { var pill = Pill(true).MarginOf(4); pill.IsHitTestVisible = false; g.Children.Add(pill); }
                deviceList.Children.Add(g);
            }
        }
        if (deviceList.Children.Count == 0 && devices.Count > 0)
        {
            var clear = Btn(compact ? Icon("restart") : Txt(T("clear")), () => { filter = 0; query = ""; Dismiss(); Refresh(); }, T("clear"));
            if (!compact) deviceList.Children.Add(Txt(T("empty"), 14, true).MarginOf(16, 15, 0, 8));
            deviceList.Children.Add(clear.Place(H.Center));
        }
    }
}
