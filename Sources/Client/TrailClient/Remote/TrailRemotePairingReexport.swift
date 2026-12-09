// The commit-then-reveal code lives in `TrailRemotePairing` so the daemon computes the same bytes
// without depending on the client; clients keep reaching it through `TrailClient`.
@_exported import TrailRemotePairing
