//! One host XPC connection to one guest CoreDevice feature service.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::TrailResult;

use crate::native::{XpcDictionary, XpcObject};

/// What a streaming request receives, in order: pushed messages, then exactly one terminal.
#[derive(Debug, Clone)]
pub enum IosCoreDeviceStreamEvent {
    Pushed(XpcObject),
    FinalReply(XpcObject),
    /// The connection failed or was interrupted: the provider's stream for this peer is gone.
    ConnectionLost {
        interrupted: bool,
    },
}

pub type IosCoreDeviceStreamHandler = Arc<dyn Fn(IosCoreDeviceStreamEvent) + Send + Sync>;

/// Injectable so the client, the stream bookkeeping and the writers are testable against an
/// in-process peer.
#[async_trait]
pub trait IosCoreDeviceChannel: Send + Sync {
    /// Sends `message` and resolves with its reply, or fails on an XPC error or the deadline.
    async fn request(&self, message: XpcObject, timeout: Duration) -> TrailResult<XpcObject>;
    /// Sends a message that expects no reply.
    fn send(&self, message: &XpcObject) -> TrailResult<()>;
    /// Sends `message` and hands every message the peer pushes back, then the final reply, to
    /// `events`. Used once per channel: a subscription owns its connection.
    fn stream(&self, message: &XpcObject, events: IosCoreDeviceStreamHandler);
    /// Answers a pushed message, filled in by `fill`. Nothing happens for one that expects no
    /// reply.
    fn reply(&self, message: &XpcObject, fill: &mut dyn FnMut(&mut XpcDictionary));
    fn is_invalidated(&self) -> bool;
    fn cancel(&self);
}
