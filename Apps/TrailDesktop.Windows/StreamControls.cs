using System.Threading.Channels;

namespace TrailDesktop;

// The daemon accepts at most two pending controls. Keep just one in flight,
// including while opening. A socket owns its queue and acknowledgements.
internal sealed class StreamControls
{
    sealed class Control(object body, string? gesture, string? phase)
    {
        public object Body = body;
        public readonly string? Gesture = gesture, Phase = phase;
    }

    readonly Channel<Control> queue = Channel.CreateBounded<Control>(256);
    readonly object sync = new();
    Control? tail;
    string? waitingFor, requestType;
    TaskCompletionSource<bool>? response;

    public void Enqueue(object body) => Enqueue(body, null, null);

    void Enqueue(object body, string? gesture, string? phase)
    {
        lock (sync)
        {
            if (phase == "moved" && tail?.Phase == "moved" && tail.Gesture == gesture)
            {
                tail.Body = body;
                return;
            }
            var next = new Control(body, gesture, phase);
            if (queue.Writer.TryWrite(next)) tail = next;
            else queue.Writer.TryComplete(new TrailException("stream_overflow"));
        }
    }

    public void Acknowledge(JsonElement reply)
    {
        var type = reply.Str("type");
        lock (sync)
        {
            if (response == null || reply.Str("correlationId") != waitingFor) return;
            bool matches = requestType switch
            {
                "stream.open" => type == "stream.opened",
                "stream.requestKeyframe" => type == "stream.keyframeRequested",
                "stream.pointer" => type is "stream.pointerAccepted" or "stream.pointerRejected",
                "stream.command" => type is "stream.commandAccepted" or "stream.commandRejected",
                _ => false
            };
            if (matches) response.TrySetResult(type is not ("stream.pointerRejected" or "stream.commandRejected"));
        }
    }

    sealed record ButtonPress(string Button)
    {
        public object Edge(string phase) => new
        {
            type = "stream.command", requestId = MirrorStream.RequestId(), command = "button",
            button = Button, buttonPhase = phase
        };
    }

    public void PressButton(string button) => Enqueue(new ButtonPress(button));

    // Opening can require installing and starting the Android Runner. A control
    // on an established stream should still fail quickly if the device goes away.
    internal static TimeSpan ResponseTimeout(string type) =>
        type == "stream.open" ? TimeSpan.FromMinutes(2) : TimeSpan.FromSeconds(10);

    public async Task DrainAsync(Func<object, CancellationToken, Task> send, CancellationToken ct)
    {
        async Task<bool> SendAsync(object body)
        {
            var message = JsonSerializer.SerializeToElement(body);
            var completion = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
            lock (sync)
            {
                waitingFor = message.Str("requestId");
                requestType = message.Str("type");
                response = completion;
            }
            await send(message, ct).ConfigureAwait(false);
            try { return await completion.Task.WaitAsync(ResponseTimeout(message.Str("type")), ct).ConfigureAwait(false); }
            catch (TimeoutException) { throw new TrailException("timeout"); }
        }

        long sequence = 0;
        string? rejected = null;
        await foreach (var control in queue.Reader.ReadAllAsync(ct).ConfigureAwait(false))
        {
            ct.ThrowIfCancellationRequested();
            object body;
            lock (sync)
            {
                if (tail == control) tail = null;
                if (control.Gesture != null && control.Gesture == rejected) continue;
                body = control.Body;
            }
            if (body is ButtonPress press)
            {
                // One queue item keeps both edges on the same stream and prevents overlapping holds.
                if (!await SendAsync(press.Edge("down")).ConfigureAwait(false)) continue;
                await Task.Delay(TimeSpan.FromMilliseconds(100), ct).ConfigureAwait(false);
                // Closing the stream also releases any held buttons on the daemon.
                if (!await SendAsync(press.Edge("up")).ConfigureAwait(false))
                    throw new TrailException("stream_ended");
                continue;
            }
            // Number on dequeue so coalesced moves never leave sequence gaps.
            if (body is Pointer point)
            {
                if (point.Phase == "began") sequence = 0;
                body = point.Frame(++sequence);
            }
            if (!await SendAsync(body).ConfigureAwait(false) && control.Gesture != null)
                rejected = control.Gesture;
        }
    }

    sealed record Pointer(string GestureId, string Phase, Point Position)
    {
        public object Frame(long gestureSequence) => new
        {
            type = "stream.pointer", requestId = MirrorStream.RequestId(), gestureId = GestureId, gestureSequence,
            contacts = new[] { new { id = 0, phase = Phase, point = new { x = Position.X, y = Position.Y } } }
        };
    }

    public void Contact(string gesture, string phase, Point point) =>
        Enqueue(new Pointer(gesture, phase, point), gesture, phase);
}
