#if !os(Windows)
import Hummingbird

/// Holds listener teardown until the accepted shutdown response has finished writing.
///
/// Runtime shutdown starts inside the OpenAPI handler so admission closes immediately. The
/// listener must remain alive a little longer: cancelling it before the `202 Accepted` body is
/// written creates an intermittent client-visible transport failure. This coordinator joins the
/// independently ordered runtime task and response-completion events exactly once.
actor DaemonShutdownResponseBarrier {
    typealias Emitter = @Sendable (Task<DaemonShutdownResult, Never>) async -> Void

    private let emit: Emitter
    private var shutdownTask: Task<DaemonShutdownResult, Never>?
    private var responseFinished = false
    private var emitted = false

    init(emit: @escaping Emitter) {
        self.emit = emit
    }

    func register(_ task: Task<DaemonShutdownResult, Never>) async {
        if shutdownTask == nil {
            shutdownTask = task
        }
        await emitIfReady()
    }

    func responseDidFinish() async {
        responseFinished = true
        await emitIfReady()
    }

    private func emitIfReady() async {
        guard !emitted, responseFinished, let shutdownTask else { return }
        emitted = true
        await emit(shutdownTask)
    }
}

struct DaemonShutdownResponseMiddleware<Context: RequestContext>: RouterMiddleware {
    private static var shutdownPath: String { "/v0/daemon/shutdown" }

    let barrier: DaemonShutdownResponseBarrier

    func handle(
        _ request: Request,
        context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        var response = try await next(request, context)
        guard request.method == .post,
              request.uri.path == Self.shutdownPath,
              response.status == .accepted
        else {
            return response
        }

        let body = response.body
        response.body = ResponseBody(contentLength: body.contentLength) { writer in
            do {
                try await body.write(writer)
                await barrier.responseDidFinish()
            } catch {
                // A disconnected caller must not strand a daemon that already stopped admission.
                await barrier.responseDidFinish()
                throw error
            }
        }
        return response
    }
}
#endif
