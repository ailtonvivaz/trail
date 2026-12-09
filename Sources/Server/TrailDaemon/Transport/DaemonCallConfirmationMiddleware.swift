#if !os(Windows)
import Hummingbird
import TrailRuntime

/// Turns the `Trail-Confirm: true` request header into `SessionCallConfirmation.isConfirmed` for the whole
/// handler. One rule for every operation: a missing or any other value means not confirmed,
/// including when the surrounding task already carried a confirmation.
struct DaemonCallConfirmationMiddleware<Context: RequestContext>: RouterMiddleware {
    func handle(
        _ request: Request,
        context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        let confirmed = request.headers[DaemonWireHeaders.confirm] == "true"
        return try await SessionCallConfirmation.$isConfirmed.withValue(confirmed) {
            try await next(request, context)
        }
    }
}
#endif
