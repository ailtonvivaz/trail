using System.Net.Http;
using System.Diagnostics;

using static TrailDesktop.LocationProjection;

namespace TrailDesktop;

internal static class LocationProjection
{
    internal const double LatitudeLimit = 85.0511287798066;
    internal static Point Project(double lat, double lon, int zoom)
    {
        double scale = 256 * (1 << zoom);
        double radians = Math.Clamp(lat, -LatitudeLimit, LatitudeLimit) * Math.PI / 180;
        return new((lon + 180) / 360 * scale, (1 - Math.Asinh(Math.Tan(radians)) / Math.PI) * scale / 2);
    }
    internal static (double lat, double lon) Unproject(Point point, int zoom)
    {
        double scale = 256 * (1 << zoom);
        double x = point.X / scale, y = Math.Clamp(point.Y / scale, 0, 1);
        return (Math.Atan(Math.Sinh(Math.PI * (1 - 2 * y))) * 180 / Math.PI, (x - Math.Floor(x)) * 360 - 180);
    }
    internal static double Wrap(double offset, double width) => offset - Math.Round(offset / width) * width;

    internal static (GeoPoint Center, int Zoom) Fit(GeoPoint[] road, double width, double height)
    {
        const int world = 256 << 19;
        var start = Project(road[0].Lat, road[0].Lon, 19);
        var bounds = new Rect(start, start);
        foreach (var point in road)
        {
            var p = Project(point.Lat, point.Lon, 19);
            bounds.Union(new Point(start.X + Wrap(p.X - start.X, world), p.Y));
        }
        int zoom = 19;
        while (zoom > 2 && (bounds.Width > Math.Max(1, width - 124) * (1 << (19 - zoom)) ||
                            bounds.Height > Math.Max(1, height - 84) * (1 << (19 - zoom)))) zoom--;
        var (lat, lon) = Unproject(new(bounds.X + bounds.Width / 2, bounds.Y + bounds.Height / 2), 19);
        return (new(lat, lon), zoom);
    }
}

sealed partial class Shell
{
    sealed partial class ToolPage
    {
        // Map tiles have their own unauthenticated transport. Never use the daemon client here.
        static readonly HttpClient mapClient = new(new HttpClientHandler {
            AllowAutoRedirect = false, UseCookies = false
        }) { Timeout = TimeSpan.FromSeconds(12), MaxResponseContentBufferSize = 1024 * 1024 };
        static readonly SemaphoreSlim tileSlots = new(3);
        static readonly string tileFolder = Path.Combine(Path.GetDirectoryName(OptionsPath)!, "MapTiles");
        static BitmapSource DecodeMapTile(byte[] bytes)
        {
            using var data = new MemoryStream(bytes);
            var tile = new PngBitmapDecoder(data, BitmapCreateOptions.None, BitmapCacheOption.OnLoad).Frames[0];
            if (tile.PixelWidth != 256 || tile.PixelHeight != 256) throw new InvalidDataException("Tile size");
            var bitmap = new WriteableBitmap(tile);
            bitmap.Freeze();
            return bitmap;
        }

        static async Task<BitmapSource> Tile(int zoom, int col, int row, CancellationToken ct)
        {
            await tileSlots.WaitAsync(ct);
            try
            {
                var path = Path.Combine(tileFolder, $"{zoom}-{col}-{row}.png");
                try
                {
                    if (File.GetLastWriteTimeUtc(path) > DateTime.UtcNow.AddDays(-7))
                        return DecodeMapTile(await File.ReadAllBytesAsync(path, ct).ConfigureAwait(false));
                }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or FormatException or NotSupportedException)
                {
                    Debug.WriteLine("Map cache read failed: " + ex.GetType().Name);
                }
                using var request = new HttpRequestMessage(HttpMethod.Get,
                    FormattableString.Invariant($"https://tile.openstreetmap.org/{zoom}/{col}/{row}.png"));
                request.Headers.UserAgent.ParseAdd("TrailDesktop/1.0 (+https://github.com/ailtonvivaz/trail)");
                using var response = await mapClient.SendAsync(request, ct).ConfigureAwait(false);
                response.EnsureSuccessStatusCode();
                var bytes = await response.Content.ReadAsByteArrayAsync(ct).ConfigureAwait(false);
                var result = DecodeMapTile(bytes);
                if (response.Headers.CacheControl?.NoStore != true)
                {
                    try
                    {
                        Directory.CreateDirectory(tileFolder);
                        await File.WriteAllBytesAsync(path, bytes, ct).ConfigureAwait(false);
                    }
                    catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
                    {
                        Debug.WriteLine("Map cache write failed: " + ex.GetType().Name);
                    }
                }
                return result;
            }
            finally { tileSlots.Release(); }
        }

        public void Location() => new LocationPanel(this).Show();

        sealed partial class LocationPanel(ToolPage page)
        {
            readonly Grid map = new() { Height = 272, ClipToBounds = true };
            readonly Grid surface = new() { IsHitTestVisible = false };
            readonly DrawingGroup layer = new();
            readonly DrawingBrush texture = new() { ViewboxUnits = BrushMappingMode.Absolute, Stretch = Stretch.Fill };
            RideCamera? camera;
            readonly Canvas overlay = new() { IsHitTestVisible = false };
            readonly StackPanel error = Stack();
            readonly Dictionary<(int Zoom, int X, int Y), ImageDrawing> images = [];
            Button plus = null!;
            Button minus = null!;
            Button fit = null!;
            Button ride = null!;
            Button follow = null!;
            bool repaintPending, open, following = true, overview;
            int zoom = 15;
            GeoPoint center;
            Point? drag;

            void MakeMap()
            {
                map.Fill(Hover);
                texture.Drawing = layer;
                plus = Tool("add", T("map.in"), () => Zoom(1));
                minus = Tool("remove", T("map.out"), () => Zoom(-1));
                fit = Btn(Txt(T("geo.2d"), 13, true), FitRoad, T("geo.overview"));
                ride = Btn(Txt(T("geo.3d"), 13, true), Follow, T("geo.ride"));
                foreach (var button in new[] { ride, fit })
                {
                    button.Padding = new Thickness(0);
                    button.Size(36, 36);
                }
                follow = Tool("location", T("geo.follow"), Follow);
                var controls = Box(Stack(plus, Rule(), minus, fit, ride, follow), "ControlSolidFillColorDefaultBrush", 6, Edge)
                    .Place(H.Right, V.Top).MarginOf(0, 10, 10);
                var credit = Btn(Txt(T("map.credit"), 11), () =>
                {
                    try { Process.Start(new ProcessStartInfo("https://www.openstreetmap.org/copyright") { UseShellExecute = true }); }
                    catch (System.ComponentModel.Win32Exception ex)
                    {
                        Debug.WriteLine("Opening attribution failed: " + ex.NativeErrorCode);
                        page.Message(ErrorText(ex));
                    }
                }, T("map.credit"));
                credit.Padding = new Thickness(6, 2, 6, 2);
                credit.MinHeight = 0;
                var attribution = Box(credit, "ControlSolidFillColorDefaultBrush", 2).Place(H.Right, V.Bottom);
                error.Children.Add(ToolNote(T("map.unavailable")).MarginOf(16, 8, 16, 10));
                error.Children.Add(ActionButton("retry", () =>
                {
                    images.Clear();
                    error.Visibility = Visibility.Collapsed;
                    Draw();
                }).Place(H.Center));
                error.Place(H.Stretch);
                error.Visibility = Visibility.Collapsed;
                var prompt = Stack(Icon("map", 32, Muted).Place(H.Center),
                    ToolNote(T("map.privacy")).MarginOf(24, 10, 24, 12),
                    ActionButton("map.open", () => OpenMap()).Place(H.Center)).Place(H.Stretch);
                map.Children.Add(prompt);
                map.Children.Add(attribution);
                void OpenMap()
                {
                    open = true;
                    map.Children.Clear();
                    foreach (var child in new FrameworkElement[] { surface, overlay, error, controls, attribution })
                        map.Children.Add(child);
                    if (selection != null) CenterOn(selection.Point);
                    else Follow();
                }
                map.SizeChanged += (_, _) => { if (overview) FitRoad(); else Draw(); };
                map.MouseLeftButtonDown += (_, e) =>
                {
                    if (!open || error.IsVisible || controls.IsMouseOver || attribution.IsMouseOver) return;
                    drag = e.GetPosition(map);
                    map.CaptureMouse();
                };
                map.MouseMove += (_, e) =>
                {
                    if (drag is not { } start || !map.IsMouseCaptured) return;
                    var delta = e.GetPosition(map) - start;
                    surface.RenderTransform = overlay.RenderTransform = new TranslateTransform(delta.X, delta.Y);
                };
                map.LostMouseCapture += (_, _) =>
                {
                    drag = null;
                    surface.RenderTransform = overlay.RenderTransform = Transform.Identity;
                };
                map.MouseLeftButtonUp += (_, e) =>
                {
                    if (drag is not { } start || !map.IsMouseCaptured) return;
                    var end = e.GetPosition(map);
                    var delta = end - start;
                    map.ReleaseMouseCapture();
                    var origin = Project(center.Lat, center.Lon, zoom);
                    var middle = new Point(map.ActualWidth / 2, map.Height / 2);
                    var target = delta.Length > 4 ? middle - delta : end;
                    var world = origin + (camera != null ? (Vector)camera.Offset(target) : target - middle);
                    var (a, b) = Unproject(world, zoom);
                    if (delta.Length > 4)
                    {
                        following = overview = false;
                        center = new(a, b);
                        Draw();
                    }
                    else Select(new(new(a, b), T("geo.point")));
                };
            }

            void Zoom(int step)
            {
                overview = false;
                zoom = Math.Clamp(zoom + step, 2, 19);
                Draw();
            }

            void CenterOn(GeoPoint point)
            {
                following = overview = false;
                center = point;
                if (zoom < 8) zoom = 15;
                if (Math.Abs(point.Lat) > LatitudeLimit) page.Message(T("map.poles"));
                Draw();
            }

            void Follow()
            {
                overview = false;
                following = true;
                if (Position is { } point)
                {
                    center = point;
                    if (trip.Active) zoom = trip.Status.Str("mode") == "car" ? 17 : 18;
                    else if (zoom < 8) zoom = 15;
                }
                else zoom = 2;
                Draw();
            }

            void FitRoad()
            {
                if (trip.Road.Length < 2 || map.ActualWidth < 1) return;
                following = false;
                overview = true;
                (center, zoom) = Fit(trip.Road, map.ActualWidth, map.Height);
                Draw();
            }

            RideCamera? CameraForRoute(Func<GeoPoint, Vector> offset)
            {
                if (!following || !trip.Active || trip.Road.Length < 2 || trip.Position == null) return null;
                int segment = Math.Clamp((int)trip.Number("currentSegmentIndex"), 0, trip.Road.Length - 2);
                double ahead = 40 * (256 << zoom) / (40075017 * Math.Cos(center.Lat * Math.PI / 180));
                var direction = new Vector();
                for (int i = segment + 1; i < trip.Road.Length; i++)
                {
                    var step = offset(trip.Road[i]) - direction;
                    if (step.Length > ahead)
                    {
                        direction += step * (ahead / step.Length);
                        break;
                    }
                    direction += step;
                    ahead -= step.Length;
                }
                if (direction.Length < 0.001) direction = -offset(trip.Road[segment]);
                return direction.Length > 0 ? new RideCamera(map.ActualWidth, map.Height, direction) : null;
            }

            void Draw()
            {
                if (!open || map.ActualWidth < 1 || page.token.IsCancellationRequested) return;
                plus.IsEnabled = zoom < 19;
                minus.IsEnabled = zoom > 2;
                var origin = Project(center.Lat, center.Lon, zoom);
                int scale = 1 << zoom;
                Vector Offset(GeoPoint point)
                {
                    var pixel = Project(point.Lat, point.Lon, zoom);
                    return new(Wrap(pixel.X - origin.X, scale * 256), pixel.Y - origin.Y);
                }

                camera = CameraForRoute(Offset);
                fit.Visibility = camera != null ? Visibility.Visible : Visibility.Collapsed;
                ride.Visibility = camera == null && trip.Active && trip.Road.Length > 1 ? Visibility.Visible : Visibility.Collapsed;
                follow.Visibility = trip.Active && trip.Road.Length > 1 ? Visibility.Collapsed : Visibility.Visible;
                follow.IsEnabled = Position != null;
                var area = camera?.Ground ?? new Rect(-map.ActualWidth / 2, -map.Height / 2, map.ActualWidth, map.Height);
                texture.Viewbox = new Rect(area.Size);
                double left = origin.X + area.Left, top = origin.Y + area.Top;
                var visible = new HashSet<(int, int, int)>();
                for (int y = Math.Max(0, (int)Math.Floor(top / 256)); y < scale && y * 256 < top + area.Height; y++)
                    for (int x = (int)Math.Floor(left / 256); x * 256 < left + area.Width; x++)
                    {
                        if (camera != null && !camera.Visible(new Rect(x * 256 - origin.X, y * 256 - origin.Y, 256, 256)))
                            continue;
                        var key = (zoom, x, y);
                        visible.Add(key);
                        if (!images.TryGetValue(key, out var image))
                        {
                            images[key] = image = new ImageDrawing();
                            _ = Load(image, zoom, (x % scale + scale) % scale, y);
                        }
                        image.Rect = new Rect(Math.Round(x * 256 - left), Math.Round(y * 256 - top), 256, 256);
                    }
                foreach (var key in images.Keys.Except(visible).ToArray())
                {
                    images.Remove(key);
                }

                overlay.Children.Clear();
                Point Local(GeoPoint point) => (Point)(Offset(point) - (Vector)area.TopLeft);
                void Marker(GeoPoint point, FrameworkElement child, int size)
                {
                    var pos = camera?.Screen(Offset(point)) ?? Local(point);
                    Canvas.SetLeft(child, pos.X - size / 2d);
                    Canvas.SetTop(child, pos.Y - size / 2d);
                    overlay.Children.Add(child.Size(size, size));
                }
                using (var dc = layer.Open())
                {
                    foreach (var image in images.Values)
                        if (image.ImageSource != null) dc.DrawImage(image.ImageSource, image.Rect);
                    if (trip.Road.Length > 1)
                    {
                        var line = new StreamGeometry();
                        using (var path = line.Open())
                        {
                            path.BeginFigure(Local(trip.Road[0]), false, false);
                            for (int i = 1; i < trip.Road.Length; i++) path.LineTo(Local(trip.Road[i]), true, true);
                        }
                        dc.DrawGeometry(null, new Pen(Brushes.White, 9) { LineJoin = PenLineJoin.Round }, line);
                        dc.DrawGeometry(null, new Pen((Brush)map.FindResource(Accent), 5) { LineJoin = PenLineJoin.Round }, line);
                        Marker(trip.Road[^1], Box(Icon("pin-fill", 17, AccentText), "ControlSolidFillColorDefaultBrush", 14, Edge), 28);
                    }
                }
                surface.Background = camera == null ? texture : new ImageBrush(camera.Render(layer));
                if (Position is { } current && Math.Abs(current.Lat) <= LatitudeLimit)
                    Marker(current, Box(Box(null, Accent, 7).MarginOf(3, 3, 3, 3), "ControlSolidFillColorDefaultBrush", 11, Edge), 22);
                if (selection is { } picked && Math.Abs(picked.Point.Lat) <= LatitudeLimit)
                    Marker(picked.Point, Box(Icon("location", 20, AccentText), "ControlSolidFillColorDefaultBrush", 16, Edge), 32);
            }

            async Task Load(ImageDrawing image, int z, int col, int row)
            {
                try
                {
                    var source = await Tile(z, col, row, page.token);
                    if (!page.token.IsCancellationRequested && images.ContainsValue(image))
                    {
                        image.ImageSource = source;
                        if (repaintPending) return;
                        repaintPending = true;
                        await map.Dispatcher.InvokeAsync(() =>
                        {
                            repaintPending = false;
                            Draw();
                        }, System.Windows.Threading.DispatcherPriority.Render);
                    }
                }
                catch (OperationCanceledException) when (page.token.IsCancellationRequested) { Debug.WriteLine("Map closed."); }
                catch (Exception ex) when (ex is HttpRequestException or IOException or OperationCanceledException or FormatException or NotSupportedException)
                {
                    Trace.WriteLine("Map tile unavailable: " + ex.GetType().Name);
                    if (!page.token.IsCancellationRequested && images.ContainsValue(image))
                        error.Visibility = Visibility.Visible;
                }
            }
        }
    }
}
