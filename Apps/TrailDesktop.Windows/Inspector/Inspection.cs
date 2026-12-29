using System.Text.Json;

namespace TrailDesktop;

sealed partial class Shell
{
    sealed partial class ToolPage
    {
        static string RoleTitle(string role) => T(role switch
        {
            "application" => "tools.role.application",
            "window" => "tools.role.window",
            "group" => "tools.role.group",
            "button" => "tools.role.button",
            "link" => "tools.role.link",
            "text" => "tools.role.text",
            "textField" => "tools.role.text_field",
            "searchField" => "tools.role.search_field",
            "image" => "tools.image",
            "switch" => "tools.role.switch",
            "checkbox" => "tools.role.checkbox",
            "radioButton" => "tools.role.radio_button",
            "slider" => "tools.role.slider",
            "picker" => "tools.role.picker",
            "progressIndicator" => "tools.role.progress",
            "list" => "tools.role.list",
            "cell" => "tools.role.cell",
            "tab" => "tools.role.tab",
            "tabBar" => "tools.role.tab_bar",
            "scrollView" => "tools.role.scroll_view",
            "webView" => "tools.role.web_view",
            "keyboard" => "tools.role.keyboard",
            "key" => "tools.role.key",
            _ => "tools.role.other"
        });

        public void Reader(string title)
        {
            var state = Slot();
            var navigation = Slot();
            var cursor = Slot();
            bool observingCursor = false;
            Watch("screenReader", data =>
            {
                var enabled = data.Field("state").Flag("enabled");
                var toggle = Toggle(title, enabled, "screen-reader-states",
                    next => new { deviceId, enabled = next });
                Section(state, T("inspector.screen_reader"), Row(title, toggle));
                navigation.Children.Clear();
                cursor.Children.Clear();
                if (!enabled)
                {
                    detailLife?.Cancel();
                    observingCursor = false;
                    shell.HighlightElement(default);
                    return;
                }
                if (!observingCursor)
                {
                    observingCursor = true;
                    Watch("screenReaderCursor", data =>
                    {
                        var current = data.Field("cursor");
                        shell.HighlightElement(current.Field("frame"));
                        Section(cursor, T("tools.cursor"), ToolNote(current.Str("label")).MarginOf(12, 9, 12, 9));
                    }, stop: DetailToken());
                }
                Button Command(string key, string command) =>
                    Send(key, "screen-reader-commands", () => new { deviceId, command }, reply =>
                    {
                        var phrases = reply.Items("utterances").Select(v => v.Str("text"));
                        var caption = string.Join(Environment.NewLine, phrases);
                        if (caption.Length > 0) Section(cursor, title, ToolNote(caption).MarginOf(12, 8, 12, 8));
                    });
                Section(navigation, title, Row(T("tools.cursor"), Line(
                    Command("tools.previous", "previous"), Command("reader.next", "next").MarginOf(6))),
                    Row(T("tools.cursor_action"), Command("tools.activate", "activate")));
            });
        }

        CancellationTokenSource? detailLife;
        CancellationToken DetailToken()
        {
            detailLife?.Cancel();
            detailLife?.Dispose();
            detailLife = CancellationTokenSource.CreateLinkedTokenSource(token);
            return detailLife.Token;
        }

        public void AppData()
        {
            var sources = Slot();
            var browser = Slot();
            var grid = Slot();
            string? activeSource = null;
            void Open(string sourceId)
            {
                activeSource = sourceId;
                var stop = DetailToken();
                browser.Children.Clear();
                grid.Children.Clear();
                Watch("appDataContent", data =>
                {
                    browser.Children.Clear();
                    foreach (var group in data.Items("groups"))
                    {
                        var rows = group.Items("entries").Select(entry => Row(entry.Str("key"),
                            Btn(Txt(entry.Str("value"), 13, false, Muted), () => shell.Copy(entry.Str("value")), T("tools.copy_value"))
                            .Size(182, 34))).ToArray();
                        var list = Stack();
                        browser.Children.Add(list);
                        Section(list, group.Str("name"), rows);
                    }
                    var tables = data.Items("tables").Where(t => !t.Flag("internal")).ToArray();
                    if (tables.Length == 0) return;
                    var picker = Stack();
                    browser.Children.Add(picker);
                    Section(picker, T("tools.tables"), tables.Select(item =>
                    {
                        var table = item.Str("name");
                        return Row(table, Btn(Display(item, "rowCount"), () => OpenTable(sourceId, table, grid), T("tools.open_table")));
                    }).ToArray());
                }, new { applicationId, sourceId }, stop: stop);
            }
            Watch("appDataSources", data =>
            {
                var rows = data.Items("sources").Select(item =>
                {
                    var sourceId = item.Str("sourceId");
                    return Row(item.Str("name"), ActionButton("apps.open", () => Open(sourceId)));
                });
                Section(sources, appName, rows.ToArray());
                if (activeSource != null && !data.Items("sources").Any(item => item.Str("sourceId") == activeSource))
                {
                    activeSource = null;
                    detailLife?.Cancel();
                    browser.Children.Clear();
                    grid.Children.Clear();
                }
            }, new { applicationId });
        }

        CancellationTokenSource? tableLife;

        void OpenTable(string sourceId, string table, StackPanel grid, int offset = 0)
        {
            tableLife?.Cancel();
            tableLife?.Dispose();
            tableLife = CancellationTokenSource.CreateLinkedTokenSource(detailLife!.Token);
            const int limit = 50;
            var parameters = new { applicationId, sourceId, table, offset = offset.ToString(System.Globalization.CultureInfo.InvariantCulture), limit = limit.ToString(System.Globalization.CultureInfo.InvariantCulture) };
            Watch("appDataTable", data =>
            {
                var list = new ListBox { MaxHeight = 460, FontFamily = new FontFamily("Cascadia Mono, Consolas") };
                Name(list, table);
                list.Items.Add(string.Join("   ", Values(data, "columns")));
                foreach (var row in data.Items("rows"))
                    list.Items.Add(string.Join("   ", row.EnumerateArray().Select(c => c.ToString())));
                var previous = ActionButton("tools.previous", () => OpenTable(sourceId, table, grid, offset - limit));
                var next = ActionButton("tools.next", () => OpenTable(sourceId, table, grid, offset + limit));
                previous.IsEnabled = offset > 0;
                next.IsEnabled = data.Field("totalRows").GetInt64() > offset + limit;
                Section(grid, table, list, Row(Display(data, "totalRows"), Line(previous, next.MarginOf(6))));
            }, parameters, stop: tableLife.Token);
        }
    }
}
