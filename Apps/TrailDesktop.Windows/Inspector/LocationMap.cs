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
            tile.Freeze();
            return tile;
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

        public void Location()
        {
            var live = Slot();
            var latitude = Input("tools.latitude", 24);
            var longitude = Input("tools.longitude", 24);
            bool editing = false, changing = false, open = false;
            latitude.TextChanged += (_, _) => { if (!changing) editing = true; };
            longitude.TextChanged += (_, _) => { if (!changing) editing = true; };
            var tileLayer = new Canvas { IsHitTestVisible = false };
            var map = Layers(tileLayer).Fill(Hover);
            map.Height = 256;
            map.ClipToBounds = true;
            var marker = Box(Icon("location", 22, Accent), "ControlSolidFillColorDefaultBrush", 16, Edge).Size(32,32).Place(H.Center);
            marker.IsHitTestVisible = false;
            var note = ToolNote(T("map.privacy")).MarginOf(16, 10, 16, 10);
            int zoom = 14;
            double lat = 0, lon = 0;
            CancellationTokenSource? drawing = null;
            void WriteCoordinates(double a, double b)
            {
                changing = true;
                latitude.Text = a.ToString("0.######", LanguageCulture);
                longitude.Text = b.ToString("0.######", LanguageCulture);
                changing = false;
            }
            bool ReadCoordinates(out double a, out double b)
            {
                b = 0;
                return Coordinate(latitude.Text, 90, out a) && Coordinate(longitude.Text, 180, out b);
            }
            Button plus = null!, minus = null!; StackPanel error = null!;
            var retry = ActionButton("retry", () => Draw()).Place(H.Center);
            error = Stack(ToolNote(T("map.unavailable")).MarginOf(12, 8, 12, 10), retry).Place(H.Stretch);
            plus = Tool("add", T("map.in"), () => Zoom(1));
            minus = Tool("remove", T("map.out"), () => Zoom(-1));
            var controls = Box(Stack(plus, Rule(), minus), "ControlSolidFillColorDefaultBrush", 6, Edge).Place(H.Right,V.Top).MarginOf(0, 10, 10);
            var credit = Btn(Txt(T("map.credit"), 11), () =>
            {
                try
                {
                    Process.Start(new ProcessStartInfo("https://www.openstreetmap.org/copyright") { UseShellExecute = true });
                }
                catch (System.ComponentModel.Win32Exception ex)
                {
                    Debug.WriteLine("Opening map attribution failed: " + ex.NativeErrorCode);
                    Message(ErrorText(ex));
                }
            }, T("map.credit"));
            credit.Padding = new Thickness(6, 2, 6, 2);
            credit.MinHeight = 0;
            var attribution = Box(credit, "ControlSolidFillColorDefaultBrush", 2).Place(H.Right,V.Bottom);
            void Zoom(int step)
            {
                zoom = Math.Clamp(zoom + step, 2, 19);
                Draw();
            }
            void Draw()
            {
                if (!open || map.ActualWidth < 1 || token.IsCancellationRequested) return;
                drawing?.Cancel();
                drawing?.Dispose();
                drawing = CancellationTokenSource.CreateLinkedTokenSource(token);
                var ct = drawing.Token;
                plus.IsEnabled = zoom < 19;
                minus.IsEnabled = zoom > 2;
                error.Visibility = Visibility.Collapsed;
                tileLayer.Visibility = marker.Visibility = Visibility.Visible;
                var center = Project(lat, lon, zoom);
                var left = center.X - map.ActualWidth / 2;
                var top = center.Y - map.Height / 2;
                tileLayer.Children.Clear();
                int scale = 1 << zoom;
                for (int y = Math.Max(0, (int)Math.Floor(top / 256)); y < scale && y*256 < top+map.Height; y++)
                    for (int x = (int)Math.Floor(left / 256); x*256 < left + map.ActualWidth; x++)
                    {
                        var image = new Image().Size(256,256);
                        Canvas.SetLeft(image, Math.Round(x * 256 - left));
                        Canvas.SetTop(image, Math.Round(y * 256 - top));
                        tileLayer.Children.Add(image);
                        _ = Load(image, zoom, (x % scale + scale) % scale, y, ct);
                    }
            }
            async Task Load(Image image, int z, int col, int row, CancellationToken ct)
            {
                try
                {
                    var source = await Tile(z,col,row,ct);
                    if (!ct.IsCancellationRequested) image.Source = source;
                }
                catch (OperationCanceledException) when (ct.IsCancellationRequested) { Debug.WriteLine("Map view changed"); }
                catch (Exception ex) when (ex is HttpRequestException or IOException or OperationCanceledException or FormatException or NotSupportedException)
                {
                    if (ct.IsCancellationRequested) return;
                    Trace.WriteLine("Map tile unavailable: " + ex.GetType().Name);
                    error.Visibility = Visibility.Visible;
                    tileLayer.Visibility = marker.Visibility = Visibility.Collapsed;
                }
            }
            void OpenMap()
            {
                if (ReadCoordinates(out var a,out var b))
                {
                    if (Math.Abs(a)>LatitudeLimit) { Message(T("map.poles"));return; }
                    lat = a;lon = b;
                }
                else if (latitude.Text.Trim().Length + longitude.Text.Trim().Length > 0)
                {
                    Message(T("tools.invalid_coordinates"));return;
                }
                else zoom = 2;
                Message("");
                if (!open)
                {
                    open = true;
                    map.Children.Clear();
                    foreach (var child in new FrameworkElement[]{tileLayer,marker,error,controls,attribution})map.Children.Add(child);
                    note.Text = T("map.pick");
                    map.Cursor = Cursors.Hand;
                }
                Draw();
            }
            map.Children.Add(Stack(Icon("location", 32, Muted).Place(H.Center),
                ActionButton("map.open",OpenMap).Place(H.Center).MarginOf(0,12)).Place(H.Center));
            map.SizeChanged += (_, _) => Draw();
            map.Unloaded += (_, _) =>
            {
                drawing?.Cancel();
                drawing?.Dispose();
                drawing = null;
            };
            Point? start = null;
            map.MouseLeftButtonDown += (_,e) =>
            {
                if (!open || error.IsVisible || controls.IsMouseOver || attribution.IsMouseOver) return;
                start = e.GetPosition(map);
                map.CaptureMouse();
            };
            map.MouseMove += (_,e) =>
            {
                if(start is not { } p || !map.IsMouseCaptured) return;
                var delta = e.GetPosition(map) - p;
                tileLayer.RenderTransform = new TranslateTransform(delta.X,delta.Y);
            };
            map.LostMouseCapture += (_,_) => { start = null; tileLayer.RenderTransform = Transform.Identity; };
            map.MouseLeftButtonUp += (_,e) =>
            {
                if (start is not { } p || !map.IsMouseCaptured) return;
                var end = e.GetPosition(map);
                var delta = end - p;
                map.ReleaseMouseCapture();
                var center = Project(lat,lon,zoom);
                (lat,lon) = Unproject(center + (delta.Length > 4 ? -delta : end-new Point(map.ActualWidth/2,map.Height/2)),zoom);
                editing = true;
                WriteCoordinates(lat, lon);
                Draw();
            };
            form.Children.Add(Card(map,note).MarginOf(0,12));
            var apply = ActionButton("apply", () =>
            {
                if (!ReadCoordinates(out var a, out var b)) { Message(T("tools.invalid_coordinates"));return; }
                _ = Post("locations", new { deviceId,latitude=a,longitude=b }, _=>editing=false);
            },true);
            var clear = Send("tools.restore_location","locations/clear",()=>new { deviceId }, _=>editing=false);
            apply.IsEnabled = CanChange;
            Section(Slot(),T("tools.coordinates"),
                Row(T("tools.latitude"),latitude.Size(176,32)), Row(T("tools.longitude"),longitude.Size(176,32)),
                Row(Tool("location",T("map.center"),OpenMap),Line(clear.MarginOf(0,0,8),apply)));
            Watch("location", data=>
            {
                bool set = data.Str("state")=="set";
                string current = T("tools.actual_location");
                if (set && data.Field("latitude").ValueKind == JsonValueKind.Number && data.Field("longitude").ValueKind == JsonValueKind.Number)
                {
                    var a = data.Field("latitude").GetDouble();
                    var b = data.Field("longitude").GetDouble();
                    current = string.Format(LanguageCulture,"{0:0.######}  ·  {1:0.######}",a,b);
                    if (!editing)
                    {
                        WriteCoordinates(a,b);
                        if (open && Math.Abs(a) <= LatitudeLimit && (lat != a || lon != b))
                        {
                            lat = a;
                            lon = b;
                            Draw();
                        }
                    }
                }
                Section(live,T("inspector.location"),Value(T("tools.coordinates"),current));
            });
        }
    }
}
