using System.Diagnostics;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.WebSockets;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace TrailDesktop;

sealed class TrailException(string code, string reason = "") : Exception(code)
{
    public string Code { get; } = code;
    public string Reason { get; } = reason;
}

static class Wire
{
    static readonly DateTimeOffset FoundationEpoch = new(2001, 1, 1, 0, 0, 0, TimeSpan.Zero);

    // WebSocket snapshots may encode a Foundation date as seconds since 2001 UTC.
    public static DateTimeOffset? Timestamp(this JsonElement date)
    {
        if (date.ValueKind == JsonValueKind.String)
        {
            // An offset-free value would silently inherit the computer's time zone.
            if (!date.TryGetDateTime(out var parsed) || parsed.Kind == DateTimeKind.Unspecified) return null;
            return date.TryGetDateTimeOffset(out var timestamp) ? timestamp : null;
        }
        if (date.ValueKind == JsonValueKind.Number && date.TryGetDouble(out double seconds) &&
            seconds >= (DateTimeOffset.MinValue - FoundationEpoch).TotalSeconds &&
            seconds < (DateTimeOffset.MaxValue - FoundationEpoch).TotalSeconds)
            return FoundationEpoch.AddSeconds(seconds);
        return null;
    }

    public static JsonElement Field(this JsonElement value, string key) =>
        value.ValueKind == JsonValueKind.Object && value.TryGetProperty(key, out var field) ? field : default;

    public static string Str(this JsonElement value, string key) =>
        value.Field(key) is { ValueKind: JsonValueKind.String } field ? field.GetString()! : "";

    public static bool Flag(this JsonElement value, string key) => value.Field(key).ValueKind == JsonValueKind.True;

    public static IEnumerable<JsonElement> Items(this JsonElement value, string key) =>
        value.Field(key) is { ValueKind: JsonValueKind.Array } array ? array.EnumerateArray() : [];

    public static TrailException Failure(this JsonElement response)
    {
        var code = response.Field("error").Str("code");
        if (code.Length == 0) code = response.Str("errorCode");
        if (code.Length == 0) code = response.Str("code");
        var reason = response.Field("error").Items("details").FirstOrDefault(x => x.Str("key") == "reason").Str("value");
        return new TrailException(code.Length == 0 ? "operation_failed" : code, reason);
    }
}

sealed partial class TrailClient : IDisposable
{
    // The protocol this app speaks. On one computer, app and daemon speak only the same version.
    internal const int ProtocolMajor = 0, ProtocolMinor = 7;
    static readonly string Version = $"{ProtocolMajor}.{ProtocolMinor}";
    readonly HttpClient http;
    readonly string token;
    public string InstanceId { get; } = Guid.NewGuid().ToString("D");

    TrailClient(Uri address, string credential)
    {
        token = credential;
        http = new(new HttpClientHandler { UseProxy = false, AllowAutoRedirect = false })
        {
            BaseAddress = address,
            Timeout = TimeSpan.FromMinutes(2)
        };
        http.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", token);
        http.DefaultRequestHeaders.Add("X-Trail-Protocol-Version", Version);
        http.DefaultRequestHeaders.Add("X-Trail-Client-Name", "Trail%20Desktop");
    }

    public static async Task<TrailClient> StartAsync(CancellationToken ct)
    {
        // The CLI owns the startup lock and daemon coexistence policy.
        var cli = Path.Combine(AppContext.BaseDirectory, "trail.exe");
        if (!File.Exists(cli)) throw new TrailException("missing_cli");
        var start = new ProcessStartInfo(cli, "daemon start --json")
        {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true
        };
        using var process = Process.Start(start) ?? throw new TrailException("daemon_unavailable");
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(TimeSpan.FromSeconds(30));
        var output = process.StandardOutput.BaseStream.CopyToAsync(Stream.Null, timeout.Token);
        var errors = process.StandardError.BaseStream.CopyToAsync(Stream.Null, timeout.Token);
        await Task.WhenAll(output, errors, process.WaitForExitAsync(timeout.Token));
        if (process.ExitCode != 0) throw new TrailException("daemon_unavailable");

        var home = Environment.GetEnvironmentVariable("TRAIL_HOME");
        if (string.IsNullOrWhiteSpace(home))
            home = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Trail");
        var runtime = Path.Combine(home, "runtime");
        var entry = JsonSerializer.Deserialize<JsonElement>(await File.ReadAllBytesAsync(Path.Combine(runtime, "registry-v1.json"), ct));
        var protocol = entry.Field("protocolVersion");
        if (protocol.Field("major").GetInt32() != ProtocolMajor || protocol.Field("minor").GetInt32() != ProtocolMinor)
            throw new TrailException("protocol_mismatch");
        var host = entry.Str("canonicalHost");
        var relative = entry.Str("tokenRelativePath");
        var address = new Uri("http://" + host);
        if (entry.Field("schemaVersion").GetInt32() != 1 ||
            !Regex.IsMatch(host, @"\A127\.0\.0\.1:[0-9]{1,5}\z") ||
            entry.Str("baseUrl").TrimEnd('/') != "http://" + host ||
            !Regex.IsMatch(relative, @"\Acredentials/[A-Za-z0-9._-]+\.token\z"))
            throw new TrailException("invalid_registry");

        using var daemon = Process.GetProcessById(entry.Field("pid").GetInt32());
        if (entry.Str("processStartIdentity") != $"windows:{daemon.Id}:{daemon.StartTime.ToFileTimeUtc()}")
            throw new TrailException("invalid_registry");
        var token = (await File.ReadAllTextAsync(Path.Combine(runtime, relative), ct)).TrimEnd();
        if (!Regex.IsMatch(token, @"\A[a-f0-9]{64}\z")) throw new TrailException("invalid_registry");
        var client = new TrailClient(address, token);
        try
        {
            var health = await client.GetAsync("/v0/health", timeout.Token);
            if (health.Str("status") != "ready" || health.Str("daemonBootId") != entry.Str("daemonBootId"))
                throw new TrailException("invalid_registry");
            return client;
        }
        catch
        {
            client.Dispose();
            throw;
        }
    }

    public Task<JsonElement> GetAsync(string path, CancellationToken ct) =>
        RequestAsync(new HttpRequestMessage(HttpMethod.Get, path), ct);

    static readonly HashSet<string> IdentityPaths =
    [
        "/v0/session-probes",
        "/v0/device-folds",
        "/v0/protected-screens",
        "/v0/device-fold-changes",
        "/v0/device-orientation-changes",
        "/v0/device-rotation-locks",
        "/v0/device-rotation-lock-changes",
        "/v0/captures",
        "/v0/applications/query",
        "/v0/applications/details",
        "/v0/applications/exports",
        "/v0/application-contexts",
        "/v0/application-icons",
        "/v0/application-icon-assets",
        "/v0/application-operations",
        "/v0/tool-capabilities",
        "/v0/log-backfills",
        "/v0/logs/archive-exports",
        "/v0/network-proxy-configurations",
        "/v0/network-proxy-clears",
        "/v0/network-proxy-probes",
        "/v0/network-traffic",
        "/v0/network-traffic-states",
        "/v0/react-native-statuses",
        "/v0/react-native-reconnections",
        "/v0/network-traffic-stops",
        "/v0/network-flow-queries",
        "/v0/microphone-descriptions",
        "/v0/microphone-sources",
        "/v0/device-sound-outputs",
        "/v0/device-sound-output-changes",
        "/v0/microphone-driver-descriptions",
        "/v0/microphone-driver-changes",
        "/v0/camera-descriptions",
        "/v0/host-camera-catalogs",
        "/v0/camera-sources",
        "/v0/camera-activation-confirmations",
        "/v0/camera-clears",
        "/v0/camera-runtime-health",
        "/v0/camera-runtime-restarts",
        "/v0/camera-runtime-releases",
        "/v0/camera-previews",
        "/v0/camera-code-reads",
        "/v0/tools/app-data/sources",
        "/v0/tools/app-data/content",
        "/v0/tools/app-data/table",
        "/v0/performance-samples",
        "/v0/accessibility-trees",
        "/v0/accessibility-hit-tests",
        "/v0/accessibility-settings",
        "/v0/accessibility-setting-mutations",
        "/v0/accessibility-settings-restores",
        "/v0/accessibility-service-restarts",
        "/v0/locations",
        "/v0/locations/clear",
        "/v0/location-readbacks",
        "/v0/location-searches",
        "/v0/location-trips",
        "/v0/location-trip-queries",
        "/v0/location-trip-controls",
        "/v0/app-permissions",
        "/v0/app-permissions/set",
        "/v0/app-permissions/reset",
        "/v0/biometrics/prompt",
        "/v0/biometrics/enrollment",
        "/v0/biometrics/enrollment/set",
        "/v0/regional-settings",
        "/v0/regional-setting-changes",
        "/v0/biometrics/respond",
        "/v0/clipboard/read",
        "/v0/clipboard/write",
        "/v0/screen-reader-states",
        "/v0/screen-reader-commands",
        "/v0/screen-reader-reads",
        "/v0/screen-info",
        "/v0/screen-images",
        "/v0/device-frames",
        "/v0/device-frame-diagnoses",
        "/v0/device-frame-repairs",
        "/v0/device-frame-assets",
        "/v0/device-models",
        "/v0/device-model-assets",
        "/v0/perception-snapshots",
        "/v0/scrolls",
        "/v0/input-actions",
        "/v0/synchronization-waits",
        "/v0/action-batches",
        "/v0/element-assertions",
        "/v0/scenario-runs",
        "/v0/simulator-profiles",
        "/v0/simulator-profile-changes",
        "/v0/simulator-profile-measurements",
    ];

    public Task<JsonElement> PostAsync(string path, object payload, CancellationToken ct, bool confirm = false)
    {
        var request = Post(path, payload);
        if (confirm) request.Headers.Add("Trail-Confirm", "true");
        return RequestAsync(request, ct);
    }

    // A response whose body is the asset itself.
    public async Task<byte[]> AssetAsync(string path, object payload, CancellationToken ct)
    {
        using var request = Post(path, payload);
        using var response = await http.SendAsync(request, ct);
        var data = await response.Content.ReadAsByteArrayAsync(ct);
        return response.IsSuccessStatusCode ? data : throw JsonSerializer.Deserialize<JsonElement>(data).Failure();
    }

    public Task RestartAdbAsync(CancellationToken ct)
    {
        var request = new HttpRequestMessage(HttpMethod.Post, "/v0/adb-server-restarts");
        request.Headers.Add("Trail-Confirm", "true");
        return RequestAsync(request, ct);
    }

    HttpRequestMessage Post(string path, object payload)
    {
        var body = JsonSerializer.SerializeToNode(payload)!.AsObject();
        if (IdentityPaths.Contains(path))
        {
            body["clientKind"] = "desktop";
            body["clientInstanceId"] = InstanceId;
        }
        var request = new HttpRequestMessage(HttpMethod.Post, path)
        {
            Content = new ByteArrayContent(JsonSerializer.SerializeToUtf8Bytes(body))
        };
        request.Content.Headers.ContentType = new("application/json");
        return request;
    }

    async Task<JsonElement> RequestAsync(HttpRequestMessage request, CancellationToken ct)
    {
        using (request)
        {
            if (request.RequestUri?.IsAbsoluteUri != false || request.RequestUri.OriginalString.StartsWith("//"))
                throw new ArgumentException(nameof(request));
            using var response = await http.SendAsync(request, ct);
            if (response.StatusCode == System.Net.HttpStatusCode.NoContent) return default;
            var value = JsonSerializer.Deserialize<JsonElement>(await response.Content.ReadAsByteArrayAsync(ct));
            if (!response.IsSuccessStatusCode) throw value.Failure();
            return value;
        }
    }

    public async Task<ClientWebSocket> SocketAsync(string path, CancellationToken ct)
    {
        var socket = new ClientWebSocket();
        socket.Options.Proxy = null;
        socket.Options.SetRequestHeader("Authorization", "Bearer " + token);
        socket.Options.SetRequestHeader("X-Trail-Protocol-Version", Version);
        socket.Options.SetRequestHeader("X-Trail-Client-Name", "Trail%20Desktop");
        var endpoint = new UriBuilder(http.BaseAddress!) { Scheme = "ws", Path = path };
        try
        {
            await socket.ConnectAsync(endpoint.Uri, ct);
            return socket;
        }
        catch
        {
            socket.Dispose();
            throw;
        }
    }

    public static Task SendAsync(ClientWebSocket socket, object body, CancellationToken ct) =>
        socket.SendAsync(new ArraySegment<byte>(JsonSerializer.SerializeToUtf8Bytes(body)), WebSocketMessageType.Text, true, ct);

    public static async Task<(WebSocketMessageType Kind, byte[] Data)> ReceiveAsync(ClientWebSocket socket, byte[] buffer, CancellationToken ct)
    {
        using var message = new MemoryStream();
        WebSocketReceiveResult frame;
        do
        {
            frame = await socket.ReceiveAsync(new ArraySegment<byte>(buffer), ct).ConfigureAwait(false);
            if (frame.MessageType == WebSocketMessageType.Close) throw new TrailException("daemon_unavailable");
            if (message.Length + frame.Count > 16 * 1024 * 1024) throw new InvalidDataException();
            message.Write(buffer, 0, frame.Count);
        } while (!frame.EndOfMessage);
        return (frame.MessageType, message.ToArray());
    }

    public Task FollowAsync(string path, object open, Action<JsonElement> receive, CancellationToken ct) =>
        ConsumeAsync(path, [open], receive, ct);

    public Task ObserveAsync(object[] topics, Action<JsonElement> receive, CancellationToken ct)
    {
        var requests = topics.Select((item, index) =>
        {
            var request = JsonSerializer.SerializeToNode(item)!.AsObject();
            request["type"] = "observe.subscribe";
            request["id"] = index.ToString(System.Globalization.CultureInfo.InvariantCulture);
            return request;
        });
        return ConsumeAsync("/v0/observations", requests, receive, ct);
    }

    internal sealed class ObservationRecovery(int subscriptionCount)
    {
        static readonly int[] reconnect = [0, 100, 300, 800];
        readonly Dictionary<int, (long Since, int Count)> failures = [];

        public (int Index, int Delay) Next(JsonElement item, long now)
        {
            var type = item.Str("type");
            var reason = item.Str("reason");
            var error = item.Field("error");
            var code = error.Str("code");
            if (code == "daemon_unavailable") throw item.Failure();
            if (type != "observe.unsubscribed" || !(reason == "sourceEnded" || (reason == "error" && error.Flag("retryable"))) ||
                !int.TryParse(item.Str("id"), out int index) || (uint)index >= subscriptionCount)
                throw item.Failure();

            // The source may have retired while the daemon and the other subscriptions are healthy.
            // Subscribe again for a fresh snapshot. No interactive message is ever replayed.
            var previous = failures.GetValueOrDefault(index);
            bool fresh = previous.Count == 0 || now - previous.Since > 3000;
            long since = fresh ? now : previous.Since;
            int count = fresh ? 0 : previous.Count;
            if (count >= reconnect.Length || now - since + reconnect[count] >= 3000)
                throw new TrailException("host_transport_unavailable");
            failures[index] = (since, count + 1);
            return (index, reconnect[count]);
        }
    }

    async Task ConsumeAsync(string path, IEnumerable<object> requests, Action<JsonElement> receive, CancellationToken ct)
    {
        using var socket = await SocketAsync(path, ct);
        var buffer = new byte[65536];
        if (path == "/v0/observations")
        {
            var hello = await ReceiveAsync(socket, buffer, ct);
            if (JsonSerializer.Deserialize<JsonElement>(hello.Data).Str("type") != "observe.welcome")
                throw new TrailException("protocol_mismatch");
        }
        var subscriptions = requests.ToArray();
        foreach (var request in subscriptions) await SendAsync(socket, request, ct);
        var recovery = new ObservationRecovery(subscriptions.Length);
        while (true)
        {
            var message = await ReceiveAsync(socket, buffer, ct);
            var item = JsonSerializer.Deserialize<JsonElement>(message.Data);
            ct.ThrowIfCancellationRequested();
            var type = item.Str("type");
            var reason = item.Str("reason");
            if (type == "observe.unsubscribed" && reason == "client") return;
            if (type is "observe.unsubscribed" or "observe.error" or "error")
            {
                var (index, delay) = recovery.Next(item, Environment.TickCount64);
                await Task.Delay(delay, ct);
                await SendAsync(socket, subscriptions[index], ct);
                continue;
            }
            receive(item);
        }
    }

    public void Dispose() => http.Dispose();
}
