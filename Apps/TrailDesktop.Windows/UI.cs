global using System;
global using System.Collections.Generic;
global using System.Linq;
global using System.IO;
global using System.Windows;
global using System.Windows.Controls;
global using System.Windows.Media;
global using System.Windows.Media.Imaging;
global using System.Windows.Automation;
global using System.Windows.Input;
global using System.Windows.Threading;
global using static TrailDesktop.UI;
global using H = System.Windows.HorizontalAlignment;
global using V = System.Windows.VerticalAlignment;
using System.Text.Json;
using System.Reflection;
using System.Xml.Linq;
using System.Globalization;
using System.Windows.Shapes;
using Path = System.Windows.Shapes.Path;

namespace TrailDesktop;

internal static class UI
{
    public const string Ink = "TextFillColorPrimaryBrush", Muted = "TextFillColorSecondaryBrush",
        Divider = "DividerStrokeColorDefaultBrush", CardFill = "CardBackgroundFillColorDefaultBrush",
        Edge = "CardStrokeColorDefaultBrush", Accent = "AccentFillColorDefaultBrush",
        AccentText = "AccentTextFillColorPrimaryBrush", Base = "SolidBackgroundFillColorBaseBrush",
        Layer = "LayerFillColorDefaultBrush", Hover = "SubtleFillColorSecondaryBrush",
        Success = "SystemFillColorSuccessBrush", Critical = "SystemFillColorCriticalBrush";

    static readonly Dictionary<string, JsonElement> Strings = LoadCatalog();
    static Dictionary<string, JsonElement> LoadCatalog()
    {
        using var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("TrailDesktop.Catalog");
        using var doc = JsonDocument.Parse(stream!);
        return doc.RootElement.GetProperty("strings").EnumerateObject()
            .ToDictionary(pair => pair.Name, pair => pair.Value.GetProperty("localizations").Clone());
    }

    public static string Language = CultureInfo.CurrentUICulture.Name switch
    {
        "pt-BR" => "pt-BR",
        "zh-CN" or "zh-Hans" or "zh-SG" => "zh-Hans",
        _ => "en"
    };

    public static string LabelOrDefault(string key, string fallback) => Strings.ContainsKey(key) ? T(key) : T(fallback);
    public static CultureInfo LanguageCulture => CultureInfo.GetCultureInfo(Language);
    public static string T(string key) => Local(key, Language);
    public static string Local(string key, string lang) =>
        Strings[key].GetProperty(lang).GetProperty("stringUnit").GetProperty("value").GetString()!;

    public static Style StyleOf(string key) => (Style)Application.Current.FindResource(key);
    public static SolidColorBrush Paint(string hex)
    {
        var b = new SolidColorBrush((Color)ColorConverter.ConvertFromString(hex)); b.Freeze(); return b;
    }
    public static void Name(DependencyObject item, string text) => AutomationProperties.SetName(item, text);
    public static TextBlock Txt(string text, double size = 14, bool strong = false, string? brush = null)
    {
        var t = new TextBlock
        {
            Text = text,
            FontSize = size,
            FontWeight = strong ? FontWeights.SemiBold : FontWeights.Normal,
            VerticalAlignment = V.Center,
            TextTrimming = TextTrimming.CharacterEllipsis
        };
        if (brush != null) t.SetResourceReference(TextBlock.ForegroundProperty, brush);
        return t;
    }
    public static T MarginOf<T>(this T c, double l, double t = 0, double r = 0, double b = 0) where T : FrameworkElement
    { c.Margin = new Thickness(l, t, r, b); return c; }
    public static T Size<T>(this T c, double w, double h) where T : FrameworkElement
    { c.Width = w; c.Height = h; return c; }
    public static T Fill<T>(this T c, string key) where T : FrameworkElement
    {
        c.SetResourceReference(c is Panel ? Panel.BackgroundProperty : c is Border ? Border.BackgroundProperty : Control.BackgroundProperty, key);
        return c;
    }
    public static T Place<T>(this T c, H h, V v = V.Center) where T : FrameworkElement
    { c.HorizontalAlignment = h; c.VerticalAlignment = v; return c; }
    public static StackPanel Stack(params UIElement[] elements)
    {
        var stack = new StackPanel();
        foreach (var el in elements) stack.Children.Add(el);
        return stack;
    }
    public static StackPanel Line(params UIElement[] elements)
    { var p = Stack(elements); p.Orientation = Orientation.Horizontal; return p; }
    public static DockPanel Pair(UIElement content, UIElement tail)
    {
        var panel = new DockPanel();
        DockPanel.SetDock(tail, Dock.Right);
        panel.Children.Add(tail); panel.Children.Add(content); return panel;
    }
    public static DockPanel Above(UIElement header, UIElement body)
    {
        var p = new DockPanel();
        DockPanel.SetDock(header, Dock.Top); p.Children.Add(header); p.Children.Add(body); return p;
    }
    public static Grid Layers(params UIElement[] elements)
    { var g = new Grid(); foreach (var el in elements) g.Children.Add(el); return g; }
    public static Border Box(UIElement? content, string? fill = null, double radius = 0, string? edge = null)
    {
        var b = new Border { Child = content, CornerRadius = new CornerRadius(radius) };
        if (fill != null) b.Fill(fill);
        if (edge != null) { b.SetResourceReference(Border.BorderBrushProperty, edge); b.BorderThickness = new Thickness(1); }
        return b;
    }
    public static Border Rule(bool vertical = false)
    {
        var b = Box(null, Divider); if (vertical) b.Width = 1; else b.Height = 1; return b;
    }
    public static ScrollViewer Scroll(UIElement content) => new()
    {
        Content = content,
        HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        PanningMode = PanningMode.VerticalOnly
    };
    public static Button Btn(object content, Action action, string? help = null, bool flat = true, bool primary = false)
    {
        var b = new Button { Content = content, VerticalAlignment = V.Center, Cursor = Cursors.Hand };
        if (primary) b.SetResourceReference(FrameworkElement.StyleProperty, "AccentButtonStyle");
        else if (flat) b.Style = StyleOf("Flat");
        if (help != null) { b.ToolTip = help; Name(b, help); }
        b.Click += (_, _) => action(); return b;
    }
    public static Button ActionButton(string key, Action action, bool primary = false) => Btn(T(key), action, null, false, primary);
    public static Button Tool(string icon, string label, Action action, bool show = false)
    {
        var b = Btn(show ? Line(Icon(icon), Txt(label).MarginOf(8)) : Icon(icon), action, label);
        b.MinWidth = 40; b.Height = 36; return b;
    }
    public static CheckBox Switch(string label, bool value, Action<bool> change)
    {
        var c = new CheckBox { Style = StyleOf("Switch"), IsChecked = value, Cursor = Cursors.Hand };
        Name(c, label); c.Click += (_, _) => change(c.IsChecked == true); return c;
    }
    public static ComboBox Choose(string label, IEnumerable<string> values, int index, Action<int> change, double width = 186)
    {
        var c = new ComboBox { ItemsSource = values.ToArray(), SelectedIndex = index, Width = width, VerticalAlignment = V.Center };
        Name(c, label); c.SelectionChanged += (_, _) => { if (c.SelectedIndex >= 0) change(c.SelectedIndex); }; return c;
    }
    public static Border Pill(bool vertical = false)
    {
        var pill = Box(null, Accent, 2);
        return vertical ? pill.Size(3, 18).Place(H.Left) : pill.Size(18, 3).Place(H.Center, V.Bottom);
    }
    public static MenuItem Option(string label, string? icon, Action act, bool selected = false)
    {
        var i = new MenuItem { Header = label, Icon = icon == null ? null : Icon(icon, 16), IsChecked = selected };
        i.Click += (_, _) => act(); return i;
    }
    public static ContextMenu MenuOf(params Control[] items)
    {
        var m = new ContextMenu { FontSize = 14, MinWidth = 180 };
        foreach (var i in items) m.Items.Add(i); return m;
    }
    public static void Drop(FrameworkElement target, ContextMenu menu)
    {
        menu.PlacementTarget = target;
        menu.Placement = System.Windows.Controls.Primitives.PlacementMode.Bottom;
        menu.IsOpen = true;
    }

    // The Trail SVGs use a 20-point grid. Cut layers punch through earlier paths.
    record Part(string Role, string D, double Width, bool Filled, string? Color, double Opacity);
    static readonly Dictionary<string, Part[]> Parts = new();
    static Part[] Symbol(string id)
    {
        if (Parts.TryGetValue(id, out var cached)) return cached;
        using var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream($"TrailDesktop.Icons.{id}.svg");
        var svg = XElement.Load(stream!);
        var group = svg.Descendants().First(node => (string?)node.Attribute("id") == "regular");
        var parts = group.Elements().Where(p => p.Name.LocalName == "path")
            .Select(p => new Part((string?)p.Attribute("data-role") ?? "line",
                (string)p.Attribute("d")!, (double?)p.Attribute("stroke-width") ?? 0,
                (string?)p.Attribute("fill") != "none", (string?)p.Attribute("fill"),
                (double?)p.Attribute("fill-opacity") ?? 1)).ToArray();
        Parts[id] = parts;
        return parts;
    }
    static readonly Dictionary<string, Geometry> Paths = new();
    static Geometry Drawing(string id)
    {
        if (Paths.TryGetValue(id, out var cached)) return cached;
        Geometry shape = Geometry.Empty;
        foreach (var p in Symbol(id))
        {
            if (p.Role == "screen") continue;
            var g = Geometry.Parse(p.D);
            Geometry layer = p.Filled ? g : Geometry.Empty;
            if (p.Width > 0)
            {
                var pen = new Pen(Brushes.Black, p.Width) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round, LineJoin = PenLineJoin.Round };
                var outline = g.GetWidenedPathGeometry(pen, 0.02, ToleranceType.Absolute);
                layer = p.Filled ? new CombinedGeometry(GeometryCombineMode.Union, layer, outline) : outline;
            }
            shape = new CombinedGeometry(p.Role == "cut" ? GeometryCombineMode.Exclude : GeometryCombineMode.Union, shape, layer);
        }
        shape.Freeze(); Paths[id] = shape; return shape;
    }
    public static Viewbox Icon(string id, double size = 20, string brush = Ink, bool active = false)
    {
        var canvas = new Canvas { Width = 20, Height = 20 };
        if (active) foreach (var p in Symbol(id).Where(x => x.Role == "screen"))
            canvas.Children.Add(new Path
            {
                Data = Geometry.Parse(p.D),
                Fill = p.Color is { } color && color.StartsWith('#') ? Paint(color) : SystemColors.HighlightBrush,
                Opacity = p.Opacity
            });
        if (id == "rotate-portrait")
            canvas.RenderTransform = new ScaleTransform(1.27, 1.27, 10, 10);
        var path = new Path { Data = Drawing(id) };
        path.SetResourceReference(Shape.FillProperty, brush); canvas.Children.Add(path);
        return new Viewbox { Child = canvas, Width = size, Height = size, VerticalAlignment = V.Center };
    }
}
