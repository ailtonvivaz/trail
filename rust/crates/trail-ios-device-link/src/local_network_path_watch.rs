use trail_base::EventStream;

/// What the system says about this process's Local Network permission.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IosLocalNetworkPathVerdict {
    /// macOS refuses this process the local network.
    Denied,
    /// The local network is usable.
    Allowed,
}

/// Watches the Local Network permission through the system's own path updates, so a denial is known
/// the moment it happens and a grant is known the moment it is given (no poll, no timer). The denial
/// belongs to the process, not to a phone: one watch answers for all of them, even before any phone
/// was found.
pub trait IosLocalNetworkPathWatching: Send + Sync {
    /// Verdicts, each one only when it differs from the previous. Dropping the stream closes the
    /// underlying connection.
    fn watch(&self) -> EventStream<IosLocalNetworkPathVerdict>;
}
