namespace TrailDesktop;

internal readonly record struct GeoPoint(double Lat, double Lon)
{
    public static bool CanRestore(JsonElement reply) => reply.Items("capabilities")
        .Where(c => c.Str("capabilityId") == "location")
        .SelectMany(c => c.Items("operations"))
        .Any(op => op.Str("operationId") == "clear" && op.Str("status") is "ready" or "degraded");

    public object Payload => new { latitude = Lat, longitude = Lon };
    public static GeoPoint? Read(JsonElement value) =>
        value.Field("latitude") is { ValueKind: JsonValueKind.Number } a &&
        value.Field("longitude") is { ValueKind: JsonValueKind.Number } b &&
        Math.Abs(a.GetDouble()) <= 90 && Math.Abs(b.GetDouble()) <= 180
            ? new(a.GetDouble(), b.GetDouble()) : null;
}

internal sealed record MapPlace(GeoPoint Point, string Name, string Detail = "", string PlaceId = "",
    string Id = "", bool Pinned = false)
{
    public static MapPlace? Read(JsonElement value) =>
        GeoPoint.Read(value.Field("coordinates")) is { } point
            ? new(point, value.Str("name"), value.Str("detail"), value.Str("placeId"), value.Str("id"), value.Flag("pinned"))
            : null;

    public Dictionary<string, object> Payload()
    {
        var data = new Dictionary<string, object> { ["coordinates"] = Point.Payload, ["name"] = Name };
        if (Detail.Length > 0) data["detail"] = Detail;
        if (PlaceId.Length > 0) data["placeId"] = PlaceId;
        return data;
    }

    public Dictionary<string, object> Pin(DateTimeOffset now)
    {
        var data = Payload();
        data["id"] = Guid.NewGuid();
        data["pinned"] = true;
        data["lastUsedAt"] = data["createdAt"] = data["updatedAt"] = now;
        return data;
    }
}

internal sealed class TripReading
{
    public JsonElement Status { get; private set; }
    public string Phase => Status.Str("phase");
    public bool Active => Phase is "routing" or "playing" or "paused";
    public GeoPoint? Position => GeoPoint.Read(Status.Field("currentCoordinates"));
    public MapPlace? Destination => MapPlace.Read(Status.Field("destination"));
    public long Revision => RevisionOf(Status);
    long roadRevision;
    GeoPoint[] road = [];

    static long RevisionOf(JsonElement data) => data.Field("pathRevision") is { ValueKind: JsonValueKind.Number } revision
        ? revision.GetInt64() : 0;

    // The two subscriptions can deliver the new status and its geometry in either order.
    public GeoPoint[] Road => Revision > 0 && Revision == roadRevision ? road : [];

    public void Update(JsonElement status) => Status = status;

    public void UpdatePath(JsonElement path)
    {
        roadRevision = RevisionOf(path);
        road = path.Items("points").Select(GeoPoint.Read).OfType<GeoPoint>().ToArray();
    }

    public double Number(string key) => Status.Field(key) is { ValueKind: JsonValueKind.Number } n ? n.GetDouble() : 0;
}
