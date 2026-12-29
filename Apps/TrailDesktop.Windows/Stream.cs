using System.Net.WebSockets;

namespace TrailDesktop;

// A stream owns its send queue and decoder. Switching targets cancels both before another target can receive input.
sealed class MirrorStream(Device device, Action<JsonElement> status, Action<BitmapSource, int> render)
{
    readonly StreamControls controls = new();
    public static string RequestId() => Guid.NewGuid().ToString("N");
    public void Send(object body) => controls.Enqueue(body);
    public void PressButton(string button) => controls.PressButton(button);
    public void Contact(string gesture, string phase, Point point) => controls.Contact(gesture, phase, point);

    public async Task RunAsync(CancellationToken ct)
    {
        using var session = CancellationTokenSource.CreateLinkedTokenSource(ct);
        using var socket = await device.Api.SocketAsync("/v0/screen-streams", session.Token);
        Send(new
        {
            type = "stream.open", requestId = RequestId(), deviceId = device.Id,
            clientKind = "desktop", clientInstanceId = device.Api.InstanceId,
            // Another Trail's screen: its Session stays as it is and takes nothing from here.
            watch = device.Held
        });

        var sender = controls.DrainAsync((body, token) => TrailClient.SendAsync(socket, body, token), session.Token);
        var receiver = Task.Run(() => DecodeAsync(socket, session.Token), session.Token);
        var done = await Task.WhenAny(sender, receiver);
        session.Cancel();
        socket.Abort();
        try { await Task.WhenAll(sender, receiver); }
        catch (Exception) when (done.IsFaulted) { await done; }
    }

    async Task DecodeAsync(ClientWebSocket socket, CancellationToken ct)
    {
        var buffer = new byte[65536];
        using var decoder = new VideoDecoder();
        var dispatcher = Application.Current.Dispatcher;
        int sentForFailure = 0;
        bool keyRequested = false;
        while (true)
        {
            var (kind, data) = await TrailClient.ReceiveAsync(socket, buffer, ct).ConfigureAwait(false);
            if (kind == WebSocketMessageType.Text)
            {
                var message = JsonSerializer.Deserialize<JsonElement>(data);
                switch (message.Str("type"))
                {
                    case "stream.closed":
                        throw message.Str("reason") is "invalidated" or "disconnected"
                            ? new TrailException("host_transport_unavailable") : new TrailException("stream_ended");
                    case "stream.error": throw message.Failure();
                    case "stream.opened":
                        if (message.Str("codec") != "h264") throw new NotSupportedException();
                        break;
                }
                controls.Acknowledge(message);
                if (message.Str("type") is "stream.pointerAccepted" or "stream.pointerRejected" or "stream.commandRejected" or "stream.commandAccepted")
                    await dispatcher.InvokeAsync(() => status(message), DispatcherPriority.Input, ct).Task.ConfigureAwait(false);
                continue;
            }

            var picture = decoder.Decode(data);
            if (decoder.NeedsKeyframe && (!keyRequested || decoder.RecoveryCount > sentForFailure))
            {
                if (decoder.RecoveryCount > 2) throw new TrailException("video_resync_failed");
                sentForFailure = decoder.RecoveryCount;
                Send(new { type = "stream.requestKeyframe", requestId = RequestId() });
            }
            keyRequested = decoder.NeedsKeyframe;
            if (picture == null) continue;
            sentForFailure = 0;
            var rotation = decoder.QuarterTurns ?? 0;
            await dispatcher.InvokeAsync(() => render(picture, rotation), DispatcherPriority.Render, ct).Task.ConfigureAwait(false);
        }
    }
}

sealed partial class Shell
{
    MirrorStream? stream;
    CancellationTokenSource? streamLife;
    bool streamReady;
    string? streamIssue;
    readonly Image display = new() { Stretch = Stretch.Fill, Focusable = true };
    readonly Border highlight = Box(null, null, 3, Accent);
    readonly Grid surface = new();
    string? gesture;
    readonly DispatcherTimer wheelIdle = new() { Interval = TimeSpan.FromMilliseconds(250) };
    readonly DispatcherTimer wheelMotion = new(DispatcherPriority.Input) { Interval = TimeSpan.FromMilliseconds(16) };
    bool scrolling, wheelAwaitingReply;
    double wheelStart, wheelTarget;
    int wheelStep;
    const int WheelSteps = 6;
    Point latest;
    int turns;
    int? heldTurns, requestedTurns;
    string? orientationRequest;
    int PhysicalTurns => requestedTurns ?? heldTurns ?? turns;
    internal static int RelativeTurns(int physical, int content) => (physical - content + 4) % 4;
    int ViewTurns => RelativeTurns(PhysicalTurns, turns);

    // The device can turn while an orientation-locked application keeps its buffer unchanged.
    // WPF inverts this layout transform for GetPosition(display), including captured gestures.
    void OrientSurface() => FitVisibleDisplay();

    async Task WatchOrientationAsync(Device d, CancellationToken ct)
    {
        try
        {
            await d.Api.ObserveAsync([new { topic = "screenGeometry", deviceId = d.Id }], update =>
            {
                if (ct.IsCancellationRequested || device != d) return;
                var value = update.Field("value");
                if (value.Str("state") == "available") value = value.Field("data");
                var radius = value.Field("geometry").Field("cornerRadii").Field("topLeft");
                var pixels = value.Field("geometry").Field("pixelSize");
                if (radius.ValueKind == JsonValueKind.Number && pixels.ValueKind == JsonValueKind.Object)
                    screenCorner = radius.GetDouble() / Math.Max(1, Math.Min(pixels.Field("width").GetDouble(), pixels.Field("height").GetDouble()));
                var pose = value.Field("geometry").Str("devicePhysicalOrientation");
                int next = Array.IndexOf(Orientations, pose);
                if (next < 0 || heldTurns == next && requestedTurns == null) return;
                heldTurns = next;
                if (next == requestedTurns)
                {
                    requestedTurns = null;
                    orientationRequest = null;
                }
                if (!streamReady) return;
                EndGesture("cancelled");
                OrientSurface();
                Mirror();
            }, ct);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (Exception error)
        {
            if (!ct.IsCancellationRequested) System.Diagnostics.Debug.WriteLine(error.GetType().Name);
        }
    }

    static readonly string[] Orientations = ["portrait", "landscapeRight", "portraitUpsideDown", "landscapeLeft"];

    void StartStream(Device d, CancellationToken ct)
    {
        StopStream();
        streamLife = CancellationTokenSource.CreateLinkedTokenSource(ct);
        _ = StreamAsync(d, streamLife.Token);
    }

    async Task StreamAsync(Device d, CancellationToken ct)
    {
        int[] backoff = [0, 100, 300, 800];
        long retrySince = 0;
        int failures = 0;
        while (!ct.IsCancellationRequested)
        {
            try
            {
                await RunStreamAsync(d, ct);
                return;
            }
            catch (Exception ex)
            {
                if (ct.IsCancellationRequested) return;
                // The other Trail has the device but no Session yet: its screen comes when it opens one.
                if (WaitsForHolder(ex, d.Held) && !streamReady) continue;
                var retry = ex is TrailException { Code: "host_transport_unavailable" or "timeout" or "daemon_unavailable" } ||
                    d.Held && ex is TrailException { Code: "device_in_use" };
                long now = Environment.TickCount64;
                if (streamReady && now - retrySince >= 3000) failures = 0;
                if (failures == 0) retrySince = now;
                ResetSurface();
                if (retry && failures < backoff.Length && now - retrySince + backoff[failures] < 3000)
                {
                    Mirror();
                    RefreshInspector();
                    try { await Task.Delay(backoff[failures++], ct); }
                    catch (OperationCanceledException) when (ct.IsCancellationRequested) { return; }
                    continue;
                }
                streamIssue = VideoFailure(ex);
                Mirror();
                RefreshInspector();
                return;
            }
        }
    }

    // The daemon bounds each wait, so asking again right away is not a busy loop.
    internal static bool WaitsForHolder(Exception error, bool held) => held && error is TrailException { Code: "timeout" };

    async Task RunStreamAsync(Device d, CancellationToken ct)
    {
        streamIssue = null;
        var active = new MirrorStream(d, message =>
        {
            if (ct.IsCancellationRequested) return;
            if (message.Str("type") == "stream.pointerAccepted" && scrolling && message.Str("gestureId") == gesture)
            {
                wheelAwaitingReply = false;
                if (wheelStep > WheelSteps) wheelIdle.Start();
                else wheelMotion.Start();
            }
            if (message.Str("type") is "stream.pointerRejected" or "stream.commandRejected")
            {
                if (message.Str("correlationId") == orientationRequest)
                {
                    requestedTurns = null;
                    orientationRequest = null;
                    OrientSurface();
                    Mirror();
                }
                if (message.Str("type") == "stream.pointerRejected" && message.Str("gestureId") == gesture)
                    EndGesture("cancelled");
                Notify(ErrorText(message.Failure()));
            }
            if (message.Str("type") == "stream.commandAccepted" && message.Str("correlationId") == orientationRequest)
            {
                heldTurns = requestedTurns;
                requestedTurns = null;
                orientationRequest = null;
            }
        }, (image, rotation) =>
        {
            if (ct.IsCancellationRequested) return;
            var resize = display.Source?.Width != image.Width || display.Source.Height != image.Height || rotation != turns;
            turns = rotation;
            display.Source = image;
            if (resize)
            {
                OrientSurface();
                // A fold changed the panel on screen: its shell is another one.
                if (d.Eligible && frames.ContainsKey(d.Id) && VisibleFrame(d) == null) _ = ResolveFrameAsync(d, ct);
            }
            if (!streamReady || resize)
            {
                streamReady = true;
                Mirror();
                RefreshInspector();
            }
        });
        stream = active;
        await active.RunAsync(ct);
    }

    static string VideoFailure(Exception ex) => ex switch
            {
                NotSupportedException or DllNotFoundException => T("video.decoder"),
                System.Runtime.InteropServices.COMException { HResult: unchecked((int)0x80040154) } => T("video.decoder"),
                System.Runtime.InteropServices.COMException or InvalidDataException or TrailException { Code: "video_resync_failed" }
                    => T("video.interrupted"),
                TrailException { Code: "host_transport_unavailable" or "stream_ended" } => T("video.interrupted"),
                _ => ErrorText(ex)
            };

    void StopStream()
    {
        streamLife?.Cancel();
        streamLife?.Dispose();
        streamLife = null;
        ResetSurface();
    }

    void ResetSurface()
    {
        EndGesture("cancelled");
        requestedTurns = null;
        orientationRequest = null;
        stream = null;
        streamReady = false;
        streamIssue = null;
        display.Source = null;
        turns = 0;
        highlight.Visibility = Visibility.Collapsed;
    }

    void PrepareDisplay()
    {
        surface.Children.Add(display);
        surface.Children.Add(highlight);
        highlight.IsHitTestVisible = false;
        highlight.Visibility = Visibility.Collapsed;
        display.Focusable = true;
        Name(display, T("mirror"));
        display.MouseLeftButtonDown += (_, e) =>
        {
            FinishScroll();
            if (!CanUse && device is { Held: true } or { Agent: true }) Nudge();
            if (!CanUse || gesture != null) return;
            latest = Coordinates(e);
            if (!display.CaptureMouse()) return;
            display.Focus();
            gesture = MirrorStream.RequestId();
            Contact("began");
            e.Handled = true;
        };
        display.MouseMove += (_, e) =>
        {
            if (gesture == null || scrolling) return;
            if (!CanUse) { EndGesture("cancelled"); return; }
            latest = Coordinates(e);
            Contact("moved");
        };
        display.MouseLeftButtonUp += (_, e) =>
        {
            if (gesture == null || scrolling) return;
            latest = Coordinates(e);
            EndGesture(CanUse ? "ended" : "cancelled");
        };
        display.LostMouseCapture += (_, _) => EndGesture("cancelled");
        // Sending down and move at the same instant turns a single detent into
        // a fling. Start each interval after its preceding frame is accepted.
        // The initial contact can take longer than the entire motion to arrive.
        wheelMotion.Tick += (_, _) =>
        {
            if (!CanUse) { EndGesture("cancelled"); return; }
            wheelMotion.Stop();
            latest.Y = WheelFrame(wheelStart, wheelTarget, ++wheelStep);
            wheelAwaitingReply = true;
            Contact("moved");
        };
        wheelIdle.Tick += (_, _) => EndGesture(CanUse ? "ended" : "cancelled");
        display.MouseWheel += (_, e) =>
        {
            if (!CanUse || gesture != null && !scrolling || e.Delta == 0) return;
            if (!scrolling)
            {
                latest = Coordinates(e);
                wheelTarget = latest.Y;
                scrolling = true;
                wheelAwaitingReply = true;
                gesture = MirrorStream.RequestId();
                Contact("began");
            }
            wheelStart = latest.Y;
            wheelTarget = ScrollPosition(wheelTarget, e.Delta);
            wheelStep = 0;
            wheelIdle.Stop();
            if (!wheelAwaitingReply) wheelMotion.Start();
            e.Handled = true;
        };
        display.TextInput += (_, e) =>
        {
            if (!CanUse || string.IsNullOrEmpty(e.Text)) return;
            FinishScroll();
            stream?.Send(new { type = "stream.command", requestId = MirrorStream.RequestId(), command = "type", text = e.Text });
            e.Handled = true;
        };
        display.KeyDown += (_, e) =>
        {
            if (!CanUse || Keyboard.Modifiers != ModifierKeys.None) return;
            if (e.Key == Key.Home) Command("home");
            else if (e.Key == Key.Escape && device!.Android) Command("back");
            else return;
            e.Handled = true;
        };
    }

    Point Coordinates(MouseEventArgs e)
    {
        var point = e.GetPosition(display);
        return new(Math.Clamp(point.X / display.ActualWidth, 0, 1), Math.Clamp(point.Y / display.ActualHeight, 0, 1));
    }

    internal static double ScrollPosition(double y, int delta) =>
        Math.Clamp(y + delta / 2400.0, 0, 1);

    internal static double WheelFrame(double start, double target, int step)
    {
        var remaining = Math.Max(0, WheelSteps - step) / (double)WheelSteps;
        return target + (start - target) * remaining * remaining;
    }

    void Contact(string phase) => stream?.Contact(gesture!, phase, latest);

    void EndGesture(string phase)
    {
        if (gesture == null) return;
        wheelMotion.Stop();
        wheelIdle.Stop();
        scrolling = false;
        wheelAwaitingReply = false;
        Contact(phase);
        gesture = null;
        if (display.IsMouseCaptured) display.ReleaseMouseCapture();
    }

    void FinishScroll()
    {
        if (!scrolling) return;
        latest.Y = wheelTarget;
        EndGesture(CanUse ? "ended" : "cancelled");
    }

    void Command(string command)
    {
        FinishScroll();
        if (CanUse) stream!.Send(new { type = "stream.command", requestId = MirrorStream.RequestId(), command });
    }

    void Rotate(int direction)
    {
        if (!CanUse) return;
        EndGesture("cancelled");
        requestedTurns = (PhysicalTurns + direction + 4) % 4;
        orientationRequest = MirrorStream.RequestId();
        OrientSurface();
        Mirror();
        stream!.Send(new { type = "stream.command", requestId = orientationRequest,
            command = "orientation", orientation = Orientations[requestedTurns.Value] });
    }

    void HighlightElement(JsonElement frame)
    {
        if (frame.ValueKind != JsonValueKind.Object)
        {
            highlight.Visibility = Visibility.Collapsed;
            return;
        }
        var width = frame.Field("width").GetDouble();
        var height = frame.Field("height").GetDouble();
        var x = frame.Field("x").GetDouble();
        var y = frame.Field("y").GetDouble();
        highlight.Margin = new Thickness(x * surface.ActualWidth, y * surface.ActualHeight,
            Math.Max(0, 1 - x - width) * surface.ActualWidth, Math.Max(0, 1 - y - height) * surface.ActualHeight);
        highlight.Visibility = Visibility.Visible;
    }
}
