using System.Globalization;
using System.Windows.Markup;

namespace TrailDesktop;

sealed partial class Shell
{
    static readonly string OptionsPath = Path.Combine(
        Environment.GetEnvironmentVariable("TRAIL_HOME") ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Trail"), "desktop.json");

    sealed record Preferences(string Language, int Theme, bool Tools, bool? Sidebar, bool Welcomed, string[]? DismissedOffers = null);

    bool welcomed;
    int? settingsTab;
    void LoadPreferences()
    {
        try
        {
            if (!File.Exists(OptionsPath)) return;
            var entry = JsonSerializer.Deserialize<Preferences>(File.ReadAllText(OptionsPath));
            if (entry == null) return;
            if (entry.Language is "en" or "pt-BR" or "zh-Hans") Language = entry.Language;
            theme = Math.Clamp(entry.Theme, 0, 2);
            showInspector = entry.Tools;
            expanded = entry.Sidebar;
            welcomed = entry.Welcomed;
            dismissedOffers.UnionWith(entry.DismissedOffers ?? []);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException)
        {
            System.Diagnostics.Debug.WriteLine(error.GetType().Name);
        }
    }

    void SavePreferences()
    {
        var temporary = OptionsPath + "." + Guid.NewGuid().ToString("N");
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(OptionsPath)!);
            File.WriteAllBytes(temporary, JsonSerializer.SerializeToUtf8Bytes(new Preferences(Language, theme, showInspector, expanded, welcomed, dismissedOffers.ToArray())));
            File.Move(temporary, OptionsPath, true);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            System.Diagnostics.Debug.WriteLine(error.GetType().Name);
            Notify(T("settings.write"));
        }
    }

    void Welcome()
    {
        var lead = Txt(T("welcome.choose"), 16, false, Muted);
        lead.TextWrapping = TextWrapping.Wrap;
        Dialog(T("brand"), Stack(Icon("devices", 64, Accent).MarginOf(0, 4, 0, 18), lead,
            Stack(WelcomeRow("android-phone", "android.detail", 1),
                WelcomeRow("agent", "settings.tab.agents", 2), WelcomeRow("scenario", "command.open_scenario", -1)).MarginOf(0, 15),
            Txt(T("shortcut.help"), 13, false, Muted).MarginOf(0, 8)),
            ActionButton("onboarding.footer.get_started", () =>
            {
                welcomed = true;
                SavePreferences();
                Dismiss();
                SettingsPage(1);
            }, true));
    }

    Button WelcomeRow(string icon, string title, int tab)
    {
        var row = Btn(Pair(Line(Icon(icon), Txt(T(title), 14, true).MarginOf(12)), Icon("chevron-right", 16, Muted)), () =>
        {
            welcomed = true;
            SavePreferences();
            Dismiss();
            if (tab < 0) OpenScenario();
            else SettingsPage(tab);
        }, T(title));
        row.Height = 46;
        row.HorizontalContentAlignment = H.Stretch;
        return row;
    }

    void Settings() => SettingsPage(0);

    void SettingsPage(int tab, string? agent = null)
    {
        Dismiss();
        var body = Stack();
        var categories = Stack();
        string[] labels = ["settings.tab.general", "settings.tab.platforms", "settings.tab.agents", "about.title"];
        string[] icons = ["settings", "devices", "agent", "info"];
        void Show(int page)
        {
            settingsTab = page;
            categories.Children.Clear();
            body.Children.Clear();
            for (int i = 0; i < labels.Length; i++)
            {
                var index = i;
                var b = Tool(icons[i], T(labels[i]), () => Show(index), true);
                if (i == page) b.Fill(Hover);
                b.HorizontalContentAlignment = H.Left;
                categories.Children.Add(b.MarginOf(4, 2, 4, 2));
            }
            body.Children.Add(Txt(T(labels[page]), 22, true).MarginOf(0, 0, 0, 20));
            switch (page)
            {
                case 0:
                    string[] languages = ["en", "pt-BR", "zh-Hans"];
                    var names = languages.Select(lang => CultureInfo.GetCultureInfo(lang).NativeName);
                    body.Children.Add(Txt(T("settings.display"), 15, true));
                    body.Children.Add(Pair(Txt(T("language")), Choose(T("language"), names, Array.IndexOf(languages, Language), index =>
                    {
                        Language = languages[index];
                        Window.Language = XmlLanguage.GetLanguage(Language);
                        SavePreferences();
                        Refresh();
                        SettingsPage(0);
                    })).MarginOf(0, 15));
                    body.Children.Add(Pair(Txt(T("appearance")), Choose(T("appearance"),
                        [T("system"), T("light"), T("dark")], theme, index =>
                    {
                        theme = index;
                        ApplyTheme();
                        SavePreferences();
                    })).MarginOf(0, 14, 0, 14));
                    body.Children.Add(Rule());
                    body.Children.Add(Pair(Txt(T("open.tools")), Switch(T("open.tools"), showInspector, value =>
                    {
                        showInspector = value;
                        Refresh();
                        SavePreferences();
                    })).MarginOf(0, 14));
                    break;
                case 1:
                    SetupPage(body);
                    break;
                case 2:
                    AgentsPage(body, agent);
                    break;
                case 3:
                    var version = typeof(App).Assembly.GetName().Version!;
                    body.Children.Add(Line(Icon("info", 36), Stack(Txt(T("brand"), 18, true),
                        Txt(version.ToString(3), 13, false, Muted)).MarginOf(12)));
                    body.Children.Add(ActionButton("command.welcome", Welcome).MarginOf(0, 22).Place(H.Left));
                    break;
            }
        }
        Show(tab);
        var pane = Box(categories, Base).Size(185, double.NaN);
        var split = new DockPanel { Height = Math.Max(248, Math.Min(444, Window.ActualHeight - 235)) };
        DockPanel.SetDock(pane, Dock.Left);
        split.Children.Add(pane);
        split.Children.Add(Scroll(body.MarginOf(22, 4, 8)));
        Dialog(T("accessibility.lens.settings"), split, null, Math.Min(760, Window.ActualWidth - 28));
        settingsTab = tab;
    }
}
