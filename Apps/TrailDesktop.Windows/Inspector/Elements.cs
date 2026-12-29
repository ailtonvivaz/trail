namespace TrailDesktop;

// The Android accessibility reading contains TalkBack stops. The perception
// snapshot also carries their native parents and bounds in screen points.
internal sealed class SnapshotHierarchy
{
    readonly ILookup<string, JsonElement> children;

    public SnapshotHierarchy(JsonElement snapshot)
    {
        var viewport = snapshot.Field("geometry").Field("viewportInScreenPoints");
        var elements = snapshot.Items("elements").ToArray();
        var ids = elements.Select(e => e.Str("elementId")).ToHashSet();
        children = elements.ToLookup(e => ids.Contains(e.Str("parentElementId")) ? e.Str("parentElementId") : "",
            e => DisplayElement(e, viewport));
    }

    public IEnumerable<JsonElement> Children(string parent) => children[parent];

    static JsonElement DisplayElement(JsonElement raw, JsonElement viewport)
    {
        var role = raw.Str("role");
        bool secure = role == "secureTextField" || raw.Flag("secure");
        var traits = new List<string>();
        if (secure) traits.Add("secure");
        if (raw.Flag("checkable")) traits.Add("checkable");
        if (raw.Flag("heading")) traits.Add("heading");
        if (raw.Flag("focused")) traits.Add("focused");
        if (raw.Flag("selected")) traits.Add("selected");
        if (raw.Flag("checked")) traits.Add("checked");
        if (raw.Field("enabled").ValueKind == JsonValueKind.False) traits.Add("disabled");
        return JsonSerializer.SerializeToElement(new
        {
            id = raw.Str("elementId"),
            role = role == "secureTextField" ? "textField" : role,
            nativeRole = raw.Str("platformRole"),
            identifier = raw.Str("accessibilityIdentifier"),
            label = raw.Str("label") is { Length: > 0 } label ? label : raw.Str("title"),
            value = secure ? "" : raw.Str("value"),
            hint = raw.Str("placeholder"),
            traits,
            frame = Normalize(raw.Field("frameInScreenPoints"), viewport)
        });
    }

    static object? Normalize(JsonElement frame, JsonElement viewport)
    {
        if (frame.ValueKind != JsonValueKind.Object || viewport.ValueKind != JsonValueKind.Object) return null;
        double scaleX = viewport.Field("width").GetDouble(), scaleY = viewport.Field("height").GetDouble();
        if (scaleX <= 0 || scaleY <= 0) return null;
        double left = frame.Field("x").GetDouble() - viewport.Field("x").GetDouble();
        double top = frame.Field("y").GetDouble() - viewport.Field("y").GetDouble();
        double x = Math.Max(0, left / scaleX), y = Math.Max(0, top / scaleY);
        double width = Math.Min(1, (left + frame.Field("width").GetDouble()) / scaleX) - x;
        double height = Math.Min(1, (top + frame.Field("height").GetDouble()) / scaleY) - y;
        if (width <= 0 || height <= 0) return null;
        return new { x, y, width, height };
    }
}

sealed partial class Shell
{
    sealed partial class ToolPage
    {
        // A new reading can renumber elements. Use the role and accessible name
        // as well as the position among siblings to keep the same row selected.
        sealed record ElementKey(string Role, string Native, string Label, string Identifier);
        sealed record ElementPath(ElementPath? Parent, ElementKey Key, int Ordinal);
        sealed record OutlineNode(JsonElement Data, ElementKey Key, string Title, string Glyph,
            int Folded, OutlineNode[] Children);

        static string ElementGlyph(string role, string[] traits, bool unnamed, bool branch)
        {
            if (traits.Contains("secure")) return "secure-field";
            if (traits.Contains("heading")) return "title";
            return role switch
            {
                "application" => "app",
                "window" or "button" or "text" or "image" or "switch" or "checkbox" or
                "slider" or "picker" or "list" or "cell" or "keyboard" or "key" => role,
                "link" => "deep-links",
                "textField" => "text-field",
                "searchField" => "search",
                "radioButton" => "radio",
                "progressIndicator" => "progress",
                "tab" or "tabBar" => "tab-bar",
                "scrollView" => "scroll-area",
                "webView" => "globe",
                _ => unnamed ? (branch ? "container" : "unknown-element") : "group"
            };
        }

        static IEnumerable<OutlineNode> BuildOutline(JsonElement data, bool compact, SnapshotHierarchy? hierarchy)
        {
            var key = new ElementKey(data.Str("role"), data.Str("nativeRole"),
                data.Str("label"), data.Str("identifier"));
            var traits = Values(data, "traits");
            var value = traits.Contains("secure") ? "" : data.Str("value");
            var title = key.Label.Length > 0 ? key.Label : value.Length > 0 ? value : key.Identifier;
            var descendants = hierarchy?.Children(data.Str("id")) ?? data.Items("children");
            var children = descendants.SelectMany(child => BuildOutline(child, compact, hierarchy)).ToArray();
            bool unnamed = title.Length == 0;
            // Android layouts can contain several empty siblings along a single path.
            // Preserve named, interactive and stateful nodes even in the compact view.
            if (compact && unnamed && traits.Length == 0 &&
                ((hierarchy != null && key.Role == "other") || (key.Role == "group" && children.Length == 1)))
            {
                foreach (var child in children) yield return child with { Folded = child.Folded + 1 };
                yield break;
            }
            yield return new(data, key, unnamed ? RoleTitle(key.Role) : title,
                ElementGlyph(key.Role, traits, unnamed, children.Length > 0), 0, children);
        }

        static IEnumerable<OutlineNode> FilterOutline(IEnumerable<OutlineNode> nodes, string query)
        {
            foreach (var node in nodes)
            {
                var key = node.Key;
                bool Matches(string text) => text.Contains(query, StringComparison.CurrentCultureIgnoreCase);
                if (query.Length == 0 || Matches(key.Label) || Matches(key.Native) || Matches(key.Identifier) ||
                    Matches(key.Role) || Matches(RoleTitle(key.Role)) || Matches(node.Data.Str("id")) ||
                    (!Values(node.Data, "traits").Contains("secure") && Matches(node.Data.Str("value"))))
                {
                    yield return node;
                    continue;
                }
                var path = FilterOutline(node.Children, query).ToArray();
                if (path.Length > 0) yield return node with { Children = path };
            }
        }

        public void Elements()
        {
            var tree = new TreeView
            {
                Background = Brushes.Transparent, BorderThickness = new Thickness(0),
                Padding = new Thickness(0), HorizontalContentAlignment = H.Stretch
            };
            Name(tree, T("inspector.accessibility_elements"));
            ScrollViewer.SetHorizontalScrollBarVisibility(tree, ScrollBarVisibility.Auto);
            ScrollViewer.SetVerticalScrollBarVisibility(tree, ScrollBarVisibility.Auto);
            var details = Stack();
            var note = ToolNote(T("tree.loading")).Place(H.Center, V.Center);
            var search = new TextBox { MaxLength = 255, VerticalContentAlignment = V.Center };
            Name(search, T("tree.search"));
            var prompt = Txt(T("tree.search"), 13, false, Muted).MarginOf(11, 0, 20);
            prompt.IsHitTestVisible = false;
            var count = Txt("", 12, false, Muted);
            var layers = new HashSet<string>();
            bool compact = true, live = true, updating = false;
            var closed = new HashSet<ElementPath>();
            JsonElement latest = default;
            SnapshotHierarchy? hierarchy = null;
            string query = "";
            ElementPath? selection = null;
            var branches = new HashSet<ElementPath>();
            var visible = new Dictionary<ElementPath, TreeViewItem>();
            var toolbar = Line();
            Button filters = null!;
            filters = Tool("filter-on", T("tree.options"), ShowOptions);
            var controls = Pair(Layers(search, prompt), filters.MarginOf(5));
            var head = Pair(Line(Txt(T("inspector.accessibility_elements"), 14, true), count.MarginOf(8)), toolbar);
            var body = new DockPanel();
            void Docked(FrameworkElement item, Dock edge)
            {
                DockPanel.SetDock(item, edge);
                body.Children.Add(item);
            }
            Docked(head.MarginOf(0, 8, 0, 5), Dock.Top);
            Docked(controls.MarginOf(0, 9), Dock.Bottom);
            Docked(details, Dock.Bottom);
            body.Children.Add(Layers(tree, note));
            form.Children.Add(body);
            void SizeBody() => body.Height = Math.Max(310, View.ActualHeight - 20 - status.ActualHeight);
            View.SizeChanged += (_, _) => SizeBody();
            status.SizeChanged += (_, _) => SizeBody();
            SizeBody();

            void ShowDetails()
            {
                details.Children.Clear();
                if (selection == null || !visible.TryGetValue(selection, out var row) ||
                    row.Tag is not OutlineNode node)
                {
                    shell.HighlightElement(default);
                    return;
                }
                var data = node.Data;
                var key = node.Key;
                shell.HighlightElement(data.Field("frame"));
                var fields = Stack();
                void Field(string name, string value)
                {
                    if (value.Length == 0) return;
                    var text = Txt(value, 12);
                    text.ToolTip = value;
                    var copy = Btn(Icon("copy", 13, Muted), () => shell.Copy(value), T("tools.copy_value"));
                    copy.Padding = new Thickness(4);
                    var line = new DockPanel();
                    line.Children.Add(Txt(T(name), 12, false, Muted).Size(96, 25));
                    line.Children.Add(Pair(text, copy));
                    fields.Children.Add(line.MarginOf(10, 0, 4));
                }
                Field("tree.role", key.Native.Length > 0 ? key.Native : RoleTitle(key.Role));
                Field("tree.label", key.Label);
                Field("tree.identifier", key.Identifier);
                var traits = Values(data, "traits");
                if (!traits.Contains("secure")) Field("tree.value", data.Str("value"));
                Field("tree.hint", data.Str("hint"));
                Field("tree.traits", string.Join(", ", traits));
                if (node.Folded > 0) Field("tree.folded", node.Folded.ToString(LanguageCulture));
                var list = Scroll(fields.MarginOf(0, 5, 0, 5));
                list.MaxHeight = 146;
                details.Children.Add(Box(list, CardFill, 5, Edge).MarginOf(0, 8));
            }

            TreeViewItem MakeRow(ElementPath path)
            {
                var row = new TreeViewItem { HorizontalContentAlignment = H.Stretch };
                void Remember(object sender, RoutedEventArgs e)
                {
                    if (e.OriginalSource != row || updating || query.Length != 0) return;
                    if (row.IsExpanded) closed.Remove(path);
                    else closed.Add(path);
                }
                row.Expanded += Remember;
                row.Collapsed += Remember;
                row.Selected += (_, e) =>
                {
                    if (updating || e.OriginalSource != row) return;
                    selection = path;
                    ShowDetails();
                };
                return row;
            }

            void UpdateHeader(TreeViewItem item, OutlineNode node)
            {
                var key = node.Key;
                var native = key.Native.Length > 0 ? key.Native.Split('.').Last() : RoleTitle(key.Role);
                var caption = node.Title;
                var role = Txt(native, 11, false, Muted).MarginOf(6);
                role.MaxWidth = 92;
                role.Visibility = native == caption ? Visibility.Collapsed : Visibility.Visible;
                var header = new DockPanel { LastChildFill = true, MinHeight = 23 };
                header.Children.Add(Icon(node.Glyph, 15, Muted).MarginOf(0, 0, 6));
                var label = Txt(caption, 13);
                label.MaxWidth = 178;
                header.Children.Add(Pair(label, role));
                item.Header = header;
                item.ToolTip = string.Join(Environment.NewLine, new[] { caption, key.Native, key.Identifier }
                    .Where(s => s.Length > 0).Distinct());
                Name(item, caption + " · " + RoleTitle(key.Role));
            }

            void Refresh()
            {
                if (latest.ValueKind != JsonValueKind.Object) return;
                var previous = visible;
                visible = [];
                branches.Clear();
                var elements = hierarchy?.Children("") ?? latest.Items("elements");
                var roots = elements.SelectMany(data => BuildOutline(data, compact, hierarchy));
                var all = new HashSet<ElementPath>();
                // Number identical siblings before filtering, so a search cannot
                // transfer selection to another element of the same name.
                var paths = new Dictionary<string, ElementPath>();
                void Index(IEnumerable<OutlineNode> nodes, ElementPath? parent)
                {
                    var seen = new Dictionary<ElementKey, int>();
                    foreach (var node in nodes)
                    {
                        var ordinal = seen.GetValueOrDefault(node.Key);
                        seen[node.Key] = ordinal + 1;
                        var path = new ElementPath(parent, node.Key, ordinal);
                        paths[node.Data.Str("id")] = path;
                        all.Add(path);
                        if (node.Children.Length > 0) branches.Add(path);
                        Index(node.Children, path);
                    }
                }
                var outline = roots.ToArray();
                Index(outline, null);
                closed.IntersectWith(all);
                if (selection != null && !all.Contains(selection)) selection = null;
                void Sync(ItemCollection items, IEnumerable<OutlineNode> nodes)
                {
                    int index = 0;
                    foreach (var node in nodes)
                    {
                        var path = paths[node.Data.Str("id")];
                        var item = previous.GetValueOrDefault(path) ?? MakeRow(path);
                        visible.Add(path, item);
                        if (item.Tag is not OutlineNode prior || prior.Title != node.Title || prior.Glyph != node.Glyph)
                            UpdateHeader(item, node);
                        item.Tag = node;
                        if (index >= items.Count || items[index] != item)
                        {
                            if (items.Contains(item)) items.Remove(item);
                            items.Insert(index, item);
                        }
                        Sync(item.Items, node.Children);
                        item.IsExpanded = item.HasItems && (query.Length > 0 || !closed.Contains(path));
                        index++;
                    }
                    while (items.Count > index) items.RemoveAt(items.Count - 1);
                }
                updating = true;
                try
                {
                    Sync(tree.Items, FilterOutline(outline, query));
                    if (selection != null && visible.TryGetValue(selection, out var row)) row.IsSelected = true;
                }
                finally { updating = false; }
                note.Visibility = visible.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
                note.Text = T(query.Length == 0 ? "tools.no_data" : "tree.no_match");
                count.Text = visible.Count.ToString(LanguageCulture);
                ShowDetails();
            }

            void Subscribe()
            {
                var stop = DetailToken();
                bool native = target.Android && applicationId.Length > 0 && layers.Count == 0;
                var parameters = native
                    ? new Dictionary<string, string> { ["applicationId"] = applicationId }
                    : new Dictionary<string, string> { ["detail"] = "full" };
                if (layers.Count > 0) parameters["include"] = string.Join(",", layers.Order(StringComparer.Ordinal));
                Watch(native ? "perception" : "accessibilityTree", data =>
                {
                    if (stop.IsCancellationRequested) return;
                    latest = data;
                    hierarchy = native ? new SnapshotHierarchy(data) : null;
                    Refresh();
                    if (!live) detailLife?.Cancel();
                }, parameters, stop: stop);
            }

            void LiveBar()
            {
                toolbar.Children.Clear();
                if (!live) toolbar.Children.Add(Tool("restart", T("tree.refresh"), Subscribe));
                var button = Btn(Line(Icon(live ? "live" : "play", 15, live ? AccentText : Muted),
                    Txt(T(live ? "tree.live" : "tree.paused"), 12).MarginOf(5)), () =>
                {
                    live = !live;
                    if (live) Subscribe();
                    else detailLife?.Cancel();
                    LiveBar();
                }, T(live ? "tree.pause" : "tree.resume"));
                toolbar.Children.Add(button);
            }

            void ShowOptions()
            {
                MenuItem LayerItem(string layer) => Option(T("tree." + layer), null, () =>
                {
                    if (!layers.Remove(layer)) layers.Add(layer);
                    UpdateFilterIcon();
                    Subscribe();
                }, layers.Contains(layer));
                void UpdateFilterIcon() => filters.Content = Icon(compact || layers.Count > 0 ? "filter-on" : "filter");
                Drop(filters, MenuOf(LayerItem("keyboard"), LayerItem("offscreen"), LayerItem("system"),
                    new Separator(), Option(T("tree.compact"), null, () =>
                    {
                        compact = !compact;
                        UpdateFilterIcon();
                        Refresh();
                    }, compact),
                    new Separator(),
                    Option(T("tree.expand"), null, () => { closed.Clear(); Refresh(); }),
                    Option(T("tree.collapse"), null, () =>
                    {
                        closed.Clear();
                        closed.UnionWith(branches.Where(path => path.Parent != null));
                        Refresh();
                    })));
            }
            search.TextChanged += (_, _) =>
            {
                prompt.Visibility = search.Text.Length > 0 ? Visibility.Hidden : Visibility.Visible;
                query = search.Text.Trim();
                Refresh();
            };
            search.KeyDown += (_, e) =>
            {
                if (e.Key == Key.Escape) { search.Clear(); e.Handled = true; }
            };
            LiveBar();
            Subscribe();
        }
    }
}
