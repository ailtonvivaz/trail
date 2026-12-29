using System.Text.Json;
using TrailDesktop;
using System.Threading.Channels;
using System.IO;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;


static void Expect<T>(T expected, T actual, string behavior)
{
    if (!EqualityComparer<T>.Default.Equals(expected, actual))
        throw new InvalidOperationException($"{behavior}: expected {expected}, got {actual}.");
}

static void TheAppSpeaksTheProtocolOfTheContract()
{
    var contract = File.ReadLines(Path.Combine(AppContext.BaseDirectory, "openapi.yaml")).First(line => line.StartsWith("  version: "));
    Expect($"  version: {TrailClient.ProtocolMajor}.{TrailClient.ProtocolMinor}.0", contract, "Protocol version");
}

static void CaptureDatesUseTheFoundationEpochOrAnAbsoluteTimestamp()
{
    var epoch = new DateTimeOffset(2001, 1, 1, 0, 0, 0, TimeSpan.Zero);
    var snapshot = JsonSerializer.SerializeToElement(new { createdAt = 1.25, video = new { durationMilliseconds = 2500 } });
    Expect(epoch.AddSeconds(1.25).LocalDateTime, Shell.CaptureDate(snapshot), "Numeric date");
    Expect(TimeSpan.FromSeconds(2.5), Shell.CaptureDuration(snapshot), "Video duration");
    var iso = JsonSerializer.SerializeToElement(new { createdAt = "2001-01-01T01:00:00+01:00" });
    Expect(epoch.LocalDateTime, Shell.CaptureDate(iso), "ISO date");
    Expect(null, Shell.CaptureDuration(iso), "Image without duration");
    var malformed = JsonSerializer.SerializeToElement(new { createdAt = 1e30, video = new { durationMilliseconds = -1 } });
    Expect(null, Shell.CaptureDate(malformed), "Out-of-range date");
    Expect(null, Shell.CaptureDuration(malformed), "Negative video duration");
}

static void StoppingAScenarioDoesNotMarkTheInterruptedStepAsFailed()
{
    var stopped = JsonSerializer.SerializeToElement(new { verdict = "failed", code = "cancelled" });
    var failed = JsonSerializer.SerializeToElement(new { verdict = "failed", code = "timeout" });
    Expect("cancelled", Shell.StepVerdict(stopped), "Stopped step");
    Expect("failed", Shell.StepVerdict(failed), "Failed step");
}

static void ThePillTracksSelectionIndependentlyOfTheObservedApp()
{
    const string first = "com.example.app", second = "com.example.other";
    var context = new AppContextState();
    static JsonElement Observe(string? selected, string? observed, string presence, string? hint = null) =>
        JsonSerializer.SerializeToElement(new
        {
            selectedApplicationId = selected,
            surfaceApplicationId = observed,
            surface = observed == null ? "unknown" : "application",
            visibleApplicationIds = observed == null ? Array.Empty<string>() : [observed],
            applicationPresence = new
            {
                origin = "unresolved",
                presence,
                observedApplicationId = observed,
                hint = hint == null ? null : new { applicationId = hint, revision = new { generation = 1, sequence = 1 } }
            }
        });
    static JsonElement Inventory(bool system = false) => JsonSerializer.SerializeToElement(new
    {
        applications = new[]
        {
            new { applicationId = first, name = "Example App", system = false },
            new { applicationId = second, name = "Other App", system }
        }
    });

    var arrival = Observe(null, first, "unknown", first);
    context.ApplyContext(arrival);
    Expect(new AppBar(first, first, null, null, null), context.Bar, "A surface alone has no lifecycle action");
    Expect(true, context.UpdateInventory(Inventory()), "The app name can arrive later");
    var observed = new AppBar(first, "Example App", null, null, null);
    Expect(observed, context.Bar, "Unselected foreground app after connection");
    Expect(false, context.ApplyContext(arrival), "Repeated observation");
    Expect(true, context.ApplyContext(Observe(first, first, "unknown", first)), "Same ID gets selected");
    Expect(new AppBar(first, "Example App", first, "unknown", null), context.Bar, "Explicit choice without a different hint");
    Expect(true, context.ApplyContext(arrival), "Same ID returns to observation only");
    Expect(observed, context.Bar, "Selection cleared");
    foreach (var presence in new[] { "foreground", "visible", "obscured", "unknown" })
    {
        context.ApplyContext(Observe(first, first, presence));
        Expect(new AppBar(first, "Example App", first, presence, null), context.Bar, presence);
    }
    context.ApplyContext(Observe(first, null, "background"));
    Expect(new AppOffer("application.presence.background", "activate", first), context.Bar.Offer, "Background app");
    context.ApplyContext(Observe(first, null, "not-running"));
    Expect(new AppOffer("application.presence.not_running", "launch", first), context.Bar.Offer, "Stopped app");
    context.ApplyContext(Observe(first, second, "unknown"));
    Expect(null, context.Bar.Offer, "The observed ID is not a switch hint");
    Expect(true, context.ApplyContext(Observe(first, second, "unknown", second)), "Hint arrives for the same selection");
    Expect(new AppOffer("app_pill.hint %@", "select", second, "Other App"), context.Bar.Offer, "Switch targets the hint");
    Expect(first, context.Bar.SelectedId, "A hint cannot change the selection");
    Expect(true, context.UpdateInventory(Inventory(system: true)), "A system app is never offered for selection");
    Expect(new AppOffer("application.presence.background", "launch", first), context.Bar.Offer, "Open without relaunch");
    context.ApplyContext(Observe(first, first, "unknown", first));
    Expect(null, context.Bar.Offer, "No suggestion for the same app");
    context.ApplyContext(JsonSerializer.SerializeToElement(new
    {
        surfaceApplicationId = second,
        applicationPresence = new { observedApplicationId = first, presence = "unknown" }
    }));
    Expect(observed, context.Bar, "The presence observation takes precedence over the surface");
    context.ApplyContext(JsonSerializer.SerializeToElement(new { surfaceApplicationId = second }));
    Expect(new AppBar(second, "Other App", null, null, null), context.Bar, "Surface without a selection or presence");
    context.ApplyContext(Observe(null, null, "unknown"));
    Expect(default(AppBar), context.Bar, "Empty observation clears the previous app");
}

static void DeviceTimeUsesTheObservedInstantAndTheDeviceZone()
{
    static JsonElement Settings(object? time, string zone) =>
        JsonSerializer.SerializeToElement(new { deviceTime = time, effectiveTimeZone = zone });
    var instant = new DateTimeOffset(2023, 7, 8, 2, 45, 30, TimeSpan.Zero);
    var epoch = new DateTimeOffset(2001, 1, 1, 0, 0, 0, TimeSpan.Zero);
    var numeric = Settings((instant - epoch).TotalSeconds, "America/Sao_Paulo");
    var iso = Settings(instant.ToOffset(TimeSpan.FromHours(2)).ToString("O"), "America/Sao_Paulo");
    var original = UI.Language;
    try
    {
        foreach (var lang in new[] { "en", "pt-BR", "zh-Hans" })
        {
            UI.Language = lang;
            string expected = instant.AddHours(-3).ToString("t", System.Globalization.CultureInfo.GetCultureInfo(lang));
            Expect(expected, Shell.DeviceTime(numeric), "Foundation seconds in the device zone");
            Expect(expected, Shell.DeviceTime(iso), "Absolute time in the device zone");
        }
        Expect(instant.ToString("t", UI.LanguageCulture), Shell.DeviceTime(Settings(instant, "UTC")), "Zone change");
        Expect(null, Shell.DeviceTime(Settings(null, "UTC")), "Missing time");
        Expect(null, Shell.DeviceTime(Settings(0, "")), "Missing device zone");
        Expect(null, Shell.DeviceTime(Settings(0, "Invalid/Zone")), "Bad device zone");
        Expect(null, Shell.DeviceTime(Settings(1e30, "UTC")), "Out of range");
        Expect(null, Shell.DeviceTime(Settings("invalid", "UTC")), "Malformed timestamp");
        Expect(null, Shell.DeviceTime(Settings("2001-01-01T00:00:00", "UTC")), "No offset for an absolute time");
    }
    finally { UI.Language = original; }
}

static void AStillFrameOccupiesTheWholeMediaInterval()
{
    var time = new ManualPlaybackTime();
    var timeline = new PlaybackTimeline(time);
    var media = TimeSpan.FromSeconds(1);
    var capture = TimeSpan.FromMilliseconds(2441);
    timeline.Seek(TimeSpan.Zero);
    timeline.Start(TimeSpan.Zero);
    time.Advance(420);
    Expect(TimeSpan.FromMilliseconds(420), timeline.Position, "Position advances without another sample");
    timeline.Pause();
    time.Advance(1100);
    Expect(TimeSpan.FromMilliseconds(420), timeline.Position, "Pausing freezes the playhead");
    timeline.Start(timeline.Position);
    time.Advance(130);
    Expect(TimeSpan.FromMilliseconds(550), timeline.Position, "Resume includes the held interval");
    timeline.Seek(capture * .55);
    timeline.Duration = media;
    Expect(media, timeline.Position, "A shorter MP4 bounds the presentation time");
    Expect(media.Ticks - 1, SilentVideo.SeekTicks(capture * .55, media), "The end is outside the seekable range");
    Expect(0L, SilentVideo.SeekTicks(TimeSpan.Zero, media), "Rewind");
    Expect(0L, SilentVideo.SeekTicks(media, TimeSpan.Zero), "Empty media has no seekable interval");
    timeline.Seek(media * .55);
    time.Advance(200);
    Expect(TimeSpan.FromMilliseconds(550), timeline.Position, "Paused seek holds the requested instant");
    timeline.Start(timeline.Position);
    time.Advance(600);
    Expect(media, timeline.Position, "Presentation stops at the end of the file");

    var tail = TimeSpan.FromMilliseconds(5871);
    timeline.Duration = tail;
    timeline.Seek(TimeSpan.FromSeconds(4));
    timeline.Start(timeline.Position);
    time.Advance(1200);
    Expect(TimeSpan.FromMilliseconds(5200), timeline.Position, "The last frame can last past its timestamp");
    timeline.Pause();
    Expect(TimeSpan.FromMilliseconds(5200).Ticks, SilentVideo.SeekTicks(timeline.Position, tail), "Seek inside the held frame");
}

static void SurfaceRotationAccountsForOrientationLockedContent()
{
    Expect(1, Shell.RelativeTurns(2, 1), "Landscape content on an upside-down device");
    Expect(3, Shell.RelativeTurns(0, 1), "Landscape content on an upright device");
    for (int turns = 0; turns < 4; ++turns)
        Expect(0, Shell.RelativeTurns(turns, turns), "Content already matches the device");
}

static void TheOtherTrailIsNamedByItsWorktreeOrDataFolder()
{
    const string profile = @"C:\Users\dev";
    Expect("feature-login", Shell.HolderName(@"C:\work\feature-login\rust\target\debug\traild.exe", @"C:\data", profile), "Worktree build");
    Expect(@"~\Trail", Shell.HolderName(@"C:\Apps\Trail\traild.exe", @"C:\Users\dev\Trail", profile), "Folder in the profile");
    Expect(@"C:\Users\developer\Trail", Shell.HolderName("", @"C:\Users\developer\Trail", profile), "Another profile with the same start");
    Expect(@"uat\home", Shell.HolderName("", @"C:\Users\dev\AppData\Local\Trail-dev\some-long-worktree\uat\home", profile), "Long folder");
}

static void ADeviceOfAnotherTrailIsWatchedUntilItIsTakenOver()
{
    static JsonElement Describe(string state, int? process) => JsonSerializer.SerializeToElement(new
    {
        deviceId = "android:TESTSERIAL01", displayState = state,
        holder = process == null ? null : new { processId = process, dataHome = @"C:\data" }
    });
    using var device = new Device(null!, Describe("inUseByOtherTrail", 7), default);
    Expect((true, true, false), (device.Available, device.Held, device.Eligible), "Held elsewhere");
    device.TakingOver = true;
    Expect((true, false, false), (device.Occupied, device.Held, device.Eligible), "Taking over");
    device.TakingOver = false;
    device.Released = device.HolderKey;
    Expect(false, device.Held, "A stale list does not give the device back");
    device.Data = Describe("inUseByOtherTrail", 8);
    Expect(true, device.Held, "Another holder");
    device.Data = Describe("on", null);
    Expect((false, true), (device.Occupied, device.Eligible), "Free device");

    var late = new TrailException("timeout");
    Expect((true, false), (Shell.WaitsForHolder(late, true), Shell.WaitsForHolder(late, false)), "No Session there yet");
    Expect(false, Shell.WaitsForHolder(new TrailException("daemon_unavailable"), true), "A Trail that cannot be reached is a failure");
}

static void TheShellAndItsScreenTurnTogether()
{
    static byte[] Png(int width, int height, Func<int, int, bool> opaque)
    {
        var pixels = new byte[width * height * 4];
        for (int y = 0; y < height; y++)
            for (int x = 0; x < width; x++)
                if (opaque(x, y)) pixels[(y * width + x) * 4 + 3] = 255;
        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(BitmapSource.Create(width, height, 96, 96, PixelFormats.Bgra32, null, pixels, width * 4)));
        using var stream = new MemoryStream();
        encoder.Save(stream);
        return stream.ToArray();
    }
    static int Alpha(BitmapSource image, int x, int y)
    {
        var pixel = new byte[4];
        image.CopyPixels(new Int32Rect(x, y, 1, 1), pixel, 4, 0);
        return pixel[3];
    }
    static object Area(double x, double y, double width, double height) => new { x, y, width, height };
    var descriptor = JsonSerializer.SerializeToElement(new
    {
        frameSize = new { width = 60, height = 100 },
        displayRect = Area(10, 20, 40, 70),
        cornerRadii = new { topLeft = 1, topRight = 2, bottomRight = 3, bottomLeft = 4 },
        screenGeometry = new { display = new { contentRotation = 0 } },
        layers = new object[]
        {
            new { role = "shell_underlay", sha256 = "shell", sourceRect = Area(0, 0, 60, 100), destinationRect = Area(0, 0, 60, 100) },
            new { role = "display_mask", sha256 = "mask", maskPolarity = "occluded_alpha", sourceRect = Area(0, 0, 40, 70), destinationRect = Area(10, 20, 40, 70) }
        }
    });
    var assets = new Dictionary<string, byte[]>
    {
        // A case five points in from each side, with a button on the right.
        ["shell"] = Png(60, 100, (x, y) => x is >= 5 and < 55 || (x < 58 && x >= 55 && y is >= 40 and < 45)),
        // Only the top left corner is covered.
        ["mask"] = Png(40, 70, (x, y) => x < 4 && y < 4)
    };
    var frame = DeviceFrame.Read(descriptor, key => assets[key]);
    Expect((new Rect(5, 0, 50, 100), 0d), (frame.Body, frame.BodyCorner), "The square case without its button");
    Expect((0, 255), (Alpha(frame.Mask!, 1, 1), Alpha(frame.Mask!, 20, 30)), "Covered corner and visible screen");
    Expect((true, false), (frame.Fits(1080, 1890), frame.Fits(1890, 1080)), "Picture of this display");

    var side = frame.For(1);
    Expect(new Size(100, 60), side.Size, "Shell on its side");
    Expect(new Rect(10, 10, 70, 40), side.Display, "Opening on its side");
    Expect(new CornerRadius(4, 1, 2, 3), side.Corners, "Corners follow the turn");
    Expect((0, 255), (Alpha(side.Mask!, 68, 1), Alpha(side.Mask!, 1, 1)), "The covered corner moves to the right");
    var back = side.For(0);
    Expect((frame.Size, frame.Display, frame.Corners), (back.Size, back.Display, back.Corners), "Back upright");

    var outside = JsonSerializer.SerializeToElement(new { frameSize = new { width = 10, height = 10 }, displayRect = Area(5, 5, 10, 10) });
    bool refused = false;
    try { DeviceFrame.Read(outside, _ => []); }
    catch (InvalidDataException) { refused = true; }
    Expect(true, refused, "A display outside the shell");
}

static void OnlyAnInterruptedSubscriptionGetsABoundedRetry()
{
    var policy = new TrailClient.ObservationRecovery(2);
    static JsonElement End(string id, string reason, bool retryable = false, string code = "") =>
        JsonSerializer.SerializeToElement(new { type = "observe.unsubscribed", id, reason, error = new { retryable, code } });

    void Terminal(JsonElement item, string code)
    {
        try { policy.Next(item, 1000); }
        catch (TrailException error)
        {
            Expect(code, error.Code, "Terminal observation error");
            return;
        }
        throw new InvalidOperationException("Unexpected resubscription.");
    }

    var retired = End("1", "sourceEnded");
    Expect((1, 0), policy.Next(retired, 0), "Recover one topic immediately");
    Expect((1, 100), policy.Next(retired, 10), "Back off");
    Expect((0, 0), policy.Next(End("0", "error", true), 20), "Separate retry budgets");
    Expect((1, 300), policy.Next(retired, 120), "Third attempt");
    Expect((1, 800), policy.Next(retired, 430), "Last attempt");
    Terminal(retired, "host_transport_unavailable");
    Terminal(End("0", "error", true, "daemon_unavailable"), "daemon_unavailable");
    Terminal(End("0", "deviceGone", true, "device_not_found"), "device_not_found");
    Terminal(End("0", "error", false, "permission_denied"), "permission_denied");
    Terminal(End("2", "sourceEnded", false, "invalid_request"), "invalid_request");
    Expect((1, 0), policy.Next(retired, 4000), "Stable subscription can recover again");
}

static async Task StreamControlsWaitForTheirOwnReplyAndKeepGestureBoundaries()
{
    using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(5));
    var ct = stop.Token;
    var controls = new StreamControls();
    var writes = Channel.CreateUnbounded<JsonElement>();
    Task Send(object frame, CancellationToken token)
    {
        writes.Writer.TryWrite(JsonSerializer.SerializeToElement(frame));
        return Task.CompletedTask;
    }
    void Reply(JsonElement request, string type) =>
        controls.Acknowledge(JsonSerializer.SerializeToElement(new { type, correlationId = request.Str("requestId") }));

    controls.Enqueue(new { type = "stream.open", requestId = "open" });
    controls.Contact("first", "began", new Point(.5, .6));
    for (int i = 1; i <= 1000; ++i)
        controls.Contact("first", "moved", new Point(.5, .6 - i / 10000.0));
    controls.Contact("first", "ended", new Point(.5, .5));
    controls.Contact("next", "began", new Point(.5, .4));
    controls.Contact("next", "moved", new Point(.5, .3));
    controls.Contact("next", "cancelled", new Point(.5, .3));
    for (int i = 0; i < 70; ++i)
        controls.Enqueue(new { type = "stream.command", requestId = i.ToString(), command = "type", text = "a" });
    controls.Enqueue(new { type = "stream.requestKeyframe", requestId = "frame" });
    var draining = controls.DrainAsync(Send, ct);
    var opening = await writes.Reader.ReadAsync(ct);
    Reply(opening, "stream.statistics");
    Reply(opening, "stream.commandAccepted");
    controls.Acknowledge(JsonSerializer.SerializeToElement(new { type = "stream.opened", correlationId = "other" }));
    Expect(false, writes.Reader.TryPeek(out _), "An unrelated reply does not release the queue");
    Reply(opening, "stream.opened");
    foreach (var (phase, number, y) in new[] { ("began", 1, .6), ("moved", 2, .5), ("ended", 3, .5) })
    {
        var pointer = await writes.Reader.ReadAsync(ct);
        Expect("first", pointer.Str("gestureId"), "Gesture identity");
        Expect((long)number, pointer.Field("gestureSequence").GetInt64(), "Contiguous gesture sequence");
        var contact = pointer.Field("contacts")[0];
        Expect(phase, contact.Str("phase"), "Pointer phase");
        Expect(y, contact.Field("point").Field("y").GetDouble(), "Latest position");
        Expect(false, writes.Reader.TryPeek(out _), "Wait for the previous response");
        Reply(pointer, "stream.pointerAccepted");
    }
    var rejected = await writes.Reader.ReadAsync(ct);
    Expect("next", rejected.Str("gestureId"), "Next gesture");
    Expect(1, rejected.Field("gestureSequence").GetInt32(), "Reset gesture sequence");
    Reply(rejected, "stream.pointerRejected");
    for (int i = 0; i < 70; ++i)
    {
        var key = await writes.Reader.ReadAsync(ct);
        Expect(i.ToString(), key.Str("requestId"), "Keyboard order");
        Expect(false, writes.Reader.TryPeek(out _), "Only one pending command");
        Reply(key, i == 0 ? "stream.commandRejected" : "stream.commandAccepted");
    }
    var last = await writes.Reader.ReadAsync(ct);
    Expect("frame", last.Str("requestId"), "Keyframe request");
    stop.Cancel();
    try { await draining; }
    catch (OperationCanceledException) when (ct.IsCancellationRequested) { return; }
    throw new InvalidOperationException("Closing the session must cancel an outstanding acknowledgement.");
}

static void WheelTicksMoveFivePercentInEitherDirection()
{
    double last = .5, distance = double.MaxValue;
    for (int step = 1; step <= 6; ++step)
    {
        var current = Shell.WheelFrame(.5, .45, step);
        Expect(true, current < last && last - current < distance, "Motion decelerates");
        distance = last - current;
        last = current;
    }
    Expect(.45, last, "Reaches the target");
    Expect(last, Shell.WheelFrame(.5, .45, 7), "Final frame is stationary");
    var position = .5;
    for (int i = 0; i < 3; ++i)
    {
        position = Shell.ScrollPosition(position, -120);
        Expect(.45, position, "One notch down");
        position = Shell.ScrollPosition(position, 120);
        Expect(.5, position, "One notch up");
    }
    Expect(0d, Shell.ScrollPosition(.01, -120), "Upper bound");
    Expect(1d, Shell.ScrollPosition(.99, 120), "Lower bound");
}

static void TheMapPreservesCoordinatesAndWrapsAtTheAntimeridian()
{
    const int zoom = 14;
    var point = LocationProjection.Project(-22.9519, -43.2105, zoom);
    var position = LocationProjection.Unproject(point, zoom);
    Expect(-22.9519, Math.Round(position.lat, 4), "Selected latitude");
    Expect(-43.2105, Math.Round(position.lon, 4), "Selected longitude");
    Expect(new Point(512, 512), LocationProjection.Project(0, 0, 2), "Equator at prime meridian");
    Expect(-90d, LocationProjection.Unproject(new Point(1280, 512), 2).lon, "Drag east across the date line");
    Expect(90d, LocationProjection.Unproject(new Point(-256, 512), 2).lon, "Drag west across the date line");
    Expect(true, double.IsFinite(LocationProjection.Project(90, 0, zoom).Y), "Finite position near pole");
}

static void TheAppMenuUpdatesWhenTheInventoryChanges()
{
    var state = new AppContextState();
    var first = new { name = "Example Air", applicationId = "com.example.air", system = false };
    var other = new { name = "Example App", applicationId = "com.example.app", system = false };
    state.UpdateInventory(JsonSerializer.SerializeToElement(new { applications = new[] { other, first } }));
    Expect(2, state.Installed.Length, "Both applications appear");
    Expect(first.applicationId, state.Installed[0].Str("applicationId"), "App menu sorted by display name");
    state.UpdateInventory(JsonSerializer.SerializeToElement(new { applications = new[] { other } }));
    Expect(other.applicationId, state.Installed.Single().Str("applicationId"), "Removed application leaves the menu");
}

static void AndroidPreservesTheNativeParentsAndUsesTheViewportForHighlights()
{
    var snapshot = JsonSerializer.SerializeToElement(new
    {
        geometry = new { viewportInScreenPoints = new { x = 10, y = 20, width = 400, height = 800 } },
        elements = new object[]
        {
            new { elementId = "node-0", role = "application" },
            new { elementId = "node-1", parentElementId = "node-0", role = "group" },
            new { elementId = "node-2", parentElementId = "node-1", role = "button", label = "Next",
                frameInScreenPoints = new { x = 110, y = 420, width = 200, height = 80 } },
            new { elementId = "node-3", parentElementId = "node-0", role = "secureTextField", value = "private" }
        }
    });
    var tree = new SnapshotHierarchy(snapshot);
    Expect("node-0", tree.Children("").Single().Str("id"), "Single root");
    Expect("node-1,node-3", string.Join(",", tree.Children("node-0").Select(e => e.Str("id"))), "Sibling order");
    Expect("", tree.Children("node-0").Last().Str("value"), "Secure text excluded from search and detail");
    var button = tree.Children("node-1").Single();
    Expect("Next", button.Str("label"), "Nested button");
    var bounds = button.Field("frame");
    Expect(.25, bounds.Field("x").GetDouble(), "Horizontal offset");
    Expect(.5, bounds.Field("y").GetDouble(), "Vertical offset");
    Expect(.5, bounds.Field("width").GetDouble(), "Relative width");
    Expect(.1, Math.Round(bounds.Field("height").GetDouble(), 4), "Relative height");
}

static void DeviceNameTracksCompatibleModelsUntilEdited()
{
    var form = new NewDeviceForm();
    var models = new[] { JsonSerializer.SerializeToElement(new { id = "a", name = "Phone A" }),
        JsonSerializer.SerializeToElement(new { id = "b", name = "Phone B" }) };
    var systems = new[] { JsonSerializer.SerializeToElement(new { version = "16", modelIds = new[] { "a" } }),
        JsonSerializer.SerializeToElement(new { version = "15", installed = true }) };
    Expect(1, form.SystemIndex(systems), "Prefer an installed system");
    form.SelectSystem(systems[1], models);
    Expect("Phone A", form.Name, "First compatible model suggests the name");
    form.WriteName("Phone A");
    form.SelectModel(models[1]);
    Expect("Phone B", form.Name, "Committing unchanged text keeps the suggestion");
    var next = form.SelectSystem(systems[0], models);
    Expect("a", next.Models.Single().Str("id"), "Only compatible models remain");
    Expect("Phone A", form.Name, "A system change can suggest another name");
    form.WriteName("Example");
    form.SelectSystem(systems[1], models);
    form.SelectModel(models[1]);
    Expect("Example", form.Name, "Keep an edited name");
    Expect(1, form.SelectSystem(systems[1], models).Index, "Keep a compatible model when catalog refreshes");
    form.WriteName("");
    form.SelectModel(models[0]);
    Expect("Phone A", form.Name, "Clearing the name resets the next suggestion");
}

static void ScenarioArgumentsPreserveWholePathsAndOpenEachFileOnce()
{
    const string name = "Example scenario.trail";
    var first = Path.GetFullPath(name);
    var second = Path.GetFullPath("Example 2.TRAIL");
    var paths = Shell.ScenarioPaths([first, @".\Example scenario.trail", second, "ignore.trail.txt", "not-a-file"]);
    Expect(2, paths.Length, "Only distinct scenario documents");
    Expect(true, paths.Contains(first), "Keep spaces in the Explorer path");
    Expect(true, paths.Contains(second), "Match the extension regardless of case");
    Expect(0, Shell.ScenarioPaths([]).Length, "Ordinary launch");
}

static void SidebarOnlyShowsActionableIssues()
{
    static JsonElement Snapshot(object value) => JsonSerializer.SerializeToElement(value);
    static JsonElement Setup(string status, object? job = null) =>
        Snapshot(new { platforms = new[] { new { platform = "android", status, job } } });
    Expect(null, SidebarSetup.Read(Setup("ready")), "Ready platform");
    Expect(null, SidebarSetup.Read(Setup("checking")), "Checking is not an issue");
    Expect("", SidebarSetup.Read(Setup("needs_action"))!.Phase, "Platform needs setup");
    var firstDevice = Snapshot(new { status = "needs_action", reason = "device_missing",
        plan = new[] { new { kind = "create_device" } } });
    Expect(true, NewDeviceForm.CanChooseModel(firstDevice), "Allow model selection for the first emulator");
    var blocked = Snapshot(new { status = "needs_action", reason = "device_missing",
        plan = new[] { new { kind = "create_device", blockedBy = new { } } } });
    Expect(false, NewDeviceForm.CanChooseModel(blocked), "Do not skip a setup blocker");
    Expect(false, NewDeviceForm.CanChooseModel(Snapshot(new { status = "needs_action", reason = "tools_missing" })),
        "Configure missing tools first");
    var download = SidebarSetup.Read(Setup("ready", new { phase = "downloading", bytesDone = 64, bytesTotal = 100 }))!;
    Expect(true, download.CanCancel, "Cancellable download");
    Expect(.64, download.Progress, "Progress fraction");
    var install = SidebarSetup.Read(Setup("needs_action", new { phase = "installing", bytesTotal = 0 }))!;
    Expect(false, install.CanCancel, "Installation cannot be cancelled");
    Expect(null, install.Progress, "No total");
    Expect(true, SidebarSetup.Read(Setup("ready", new { phase = "creating", outcome = "failed" }))!.Failed, "Failure after setup");
    Expect(null, SidebarSetup.Read(Setup("ready", new { phase = "creating", outcome = "succeeded" })), "Job completed");
    static string? Check(string code, string status, string platform = "android") =>
        SidebarSetup.AdbIssue(Snapshot(new { probes = new[] { new { platform,
            hostChecks = new[] { new { status, diagnostic = new { code } } } } } }));
    Expect(null, Check("adb_server_running", "passed"), "Healthy server");
    Expect(null, Check("adb_server_unavailable", "unknown"), "Missing signal");
    Expect(null, Check("local_network_unknown", "attention", "ios"), "Unrelated advice");
    Expect("sidebar.footer.adb_mismatch", Check("adb_server_version_mismatch", "attention"), "Version conflict");
    Expect("sidebar.footer.adb_unavailable", Check("adb_server_unavailable", "blocked"), "Server unavailable");
}

static void AgentCardsRequireAnExplicitlyUnregisteredAgent()
{
    static string Agent(string id, string detected, string registration) =>
        $"{id} (folder)\r\n  detected  {detected}\r\n  skill  not installed\r\n  mcp    {registration}\r\n";
    var codex = Agent("codex", "true", "not registered");
    var claude = Agent("claude-code", "true", "not registered");
    Expect("codex,claude-code", string.Join(",", Shell.AvailableAgents(claude + codex)), "Same order as Settings");
    Expect("codex", Shell.AvailableAgents(Agent("claude-code", "false", "not registered") + codex).Single(), "Skip undetected");
    foreach (var state in new[] { "registered", "unknown: conflict", "registered to another command" })
        Expect(0, Shell.AvailableAgents(Agent("codex", "true", state)).Length, "Respect existing or unreadable registration");
}

static void TripPathsFollowTheirMatchingRevision()
{
    static JsonElement J(object value) => JsonSerializer.SerializeToElement(value);
    var trip = new TripReading();
    var start = new GeoPoint(40, 179.99);
    var end = new GeoPoint(40.01, -179.99);
    var points = new[] { start.Payload, end.Payload };
    trip.UpdatePath(J(new { pathRevision = 7, points }));
    Expect(0, trip.Road.Length, "Do not show a path before its trip");
    trip.Update(J(new { phase = "playing", pathRevision = 7, currentCoordinates = start.Payload }));
    Expect(true, trip.Active, "Playing");
    Expect(start, trip.Position, "Device position");
    Expect(end, trip.Road[^1], "Path delivered before status");
    trip.Update(J(new { phase = "paused", pathRevision = 8 }));
    Expect(true, trip.Active, "Pause preserves controls");
    Expect(0, trip.Road.Length, "Old route hidden during a replacement");
    trip.UpdatePath(J(new { pathRevision = 8, points }));
    Expect(2, trip.Road.Length, "Status delivered before path");
    var (center, zoom) = LocationProjection.Fit(trip.Road, 370, 272);
    Expect(true, Math.Abs(center.Lon) > 179.9 && zoom >= 12, "Short way across the date line");
    trip.Update(J(new { phase = "completed", pathRevision = 8 }));
    Expect(false, trip.Active, "Arrival");
    trip.UpdatePath(J(new { pathRevision = 0, points = Array.Empty<object>() }));
    Expect(0, trip.Road.Length, "Teleport removes the route");
}

static void LocationRequestsExcludeSavedOnlyFields()
{
    var point = new GeoPoint(0, 0);
    var place = new MapPlace(point, "Example", "Street", "osm:N1");
    var saved = JsonSerializer.SerializeToElement(place.Pin(DateTimeOffset.UnixEpoch));
    var item = MapPlace.Read(saved)!;
    Expect(true, Guid.TryParse(item.Id, out _) && item.Pinned, "New pin");
    var destination = JsonSerializer.SerializeToElement(item.Payload());
    Expect(false, destination.TryGetProperty("id", out _) || destination.TryGetProperty("pinned", out _), "Destination excludes local state");
    Expect(place, MapPlace.Read(destination), "Resolver identity and coordinates survive");
    Expect(null, GeoPoint.Read(JsonSerializer.SerializeToElement(new { latitude = 91, longitude = 2 })), "Reject invalid coordinate");
}

static void RideCameraFollowsTheRoadAndPreservesMapClicks()
{
    foreach (var direction in new[] { new System.Windows.Vector(0, -1), new System.Windows.Vector(4, 3) })
    {
        var camera = new RideCamera(360, 272, direction);
        var center = new System.Windows.Point(180, 136);
        Expect(center, camera.Screen(default), "Camera centered on device");
        var front = camera.Screen(direction * 20);
        var back = camera.Screen(-direction * 20);
        Expect(true, Math.Abs(front.X - center.X) < 1e-6 && front.Y < center.Y, "Travel points up");
        Expect(true, center.Y - front.Y < back.Y - center.Y, "Perspective foreshortens the distance ahead");
        foreach (var click in new[] { new System.Windows.Point(1, 1), new System.Windows.Point(350, 268), center })
        {
            var ground = camera.Offset(click);
            Expect(true, camera.Ground.Contains(ground), "Visible map contains the tap");
            Expect(true, (camera.Screen((System.Windows.Vector)ground) - click).Length < 1e-6, "Match the tapped location");
        }
    }
}

RideCameraFollowsTheRoadAndPreservesMapClicks();
static void LocationRestorationFollowsTheOperationCapability()
{
    static JsonElement Capabilities(string capabilityId, string status) =>
        JsonSerializer.SerializeToElement(new { capabilities = new[] { new
        {
            capabilityId,
            operations = new[] { new { operationId = "set", status = "ready" }, new { operationId = "clear", status } }
        } } });
    Expect(false, GeoPoint.CanRestore(Capabilities("location", "unavailable")), "A settable location need not be clearable");
    Expect(false, GeoPoint.CanRestore(Capabilities("clipboard", "ready")), "Another clear operation does not qualify");
    Expect(true, GeoPoint.CanRestore(Capabilities("location", "ready")), "A device that can restore its location");
}

LocationRestorationFollowsTheOperationCapability();
TripPathsFollowTheirMatchingRevision();
LocationRequestsExcludeSavedOnlyFields();
if (args is ["--location"]) return;

MonitorChecks.Run();
if (args is ["--monitor"]) return;

static async Task ButtonEdgesStayTogetherOnOneStream()
{
    using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(5));
    var controls = new StreamControls();
    var sent = new List<string>();
    controls.PressButton("volumeUp");
    controls.PressButton("volumeDown");
    controls.PressButton("power");
    Task Send(object frame, CancellationToken token)
    {
        var request = JsonSerializer.SerializeToElement(frame);
        Expect("stream.command", request.Str("type"), "Hardware stream");
        Expect("button", request.Str("command"), "Hardware command");
        string edge = request.Str("button") + "/" + request.Str("buttonPhase");
        sent.Add(edge);
        var type = edge is "volumeDown/down" or "power/up" ? "stream.commandRejected" : "stream.commandAccepted";
        controls.Acknowledge(JsonSerializer.SerializeToElement(new { type, correlationId = request.Str("requestId") }));
        return Task.CompletedTask;
    }
    try
    {
        await controls.DrainAsync(Send, stop.Token);
        throw new InvalidOperationException("A rejected release must end the stream.");
    }
    catch (TrailException error) when (error.Code == "stream_ended")
    {
        Expect("volumeUp/down volumeUp/up volumeDown/down power/down power/up", string.Join(" ", sent),
            "A rejected press has no release and cannot interrupt another press");
    }
}

Expect(TimeSpan.FromMinutes(2), StreamControls.ResponseTimeout("stream.open"), "Allow a cold Runner launch");
Expect(TimeSpan.FromSeconds(10), StreamControls.ResponseTimeout("stream.command"), "A warm command remains bounded");
await ButtonEdgesStayTogetherOnOneStream();
if (args is ["--buttons"]) return;

SidebarOnlyShowsActionableIssues();
AgentCardsRequireAnExplicitlyUnregisteredAgent();
if (args is ["--sidebar"]) return;


ScenarioArgumentsPreserveWholePathsAndOpenEachFileOnce();
if (args is ["--scenario-files"]) return;

DeviceNameTracksCompatibleModelsUntilEdited();
AndroidPreservesTheNativeParentsAndUsesTheViewportForHighlights();
TheMapPreservesCoordinatesAndWrapsAtTheAntimeridian();
TheAppMenuUpdatesWhenTheInventoryChanges();
if (args is ["--inspector"]) return;

WheelTicksMoveFivePercentInEitherDirection();
await StreamControlsWaitForTheirOwnReplyAndKeepGestureBoundaries();

TheAppSpeaksTheProtocolOfTheContract();
CaptureDatesUseTheFoundationEpochOrAnAbsoluteTimestamp();
StoppingAScenarioDoesNotMarkTheInterruptedStepAsFailed();
ThePillTracksSelectionIndependentlyOfTheObservedApp();
AStillFrameOccupiesTheWholeMediaInterval();
DeviceTimeUsesTheObservedInstantAndTheDeviceZone();
SurfaceRotationAccountsForOrientationLockedContent();
TheOtherTrailIsNamedByItsWorktreeOrDataFolder();
ADeviceOfAnotherTrailIsWatchedUntilItIsTakenOver();
TheShellAndItsScreenTurnTogether();
OnlyAnInterruptedSubscriptionGetsABoundedRetry();
Console.WriteLine("Trail Desktop regression checks passed.");

sealed class ManualPlaybackTime : TimeProvider
{
    long timestamp;
    public override long TimestampFrequency => TimeSpan.TicksPerSecond;
    public override long GetTimestamp() => timestamp;
    public void Advance(int milliseconds) => timestamp += milliseconds * TimeSpan.TicksPerMillisecond;
}
