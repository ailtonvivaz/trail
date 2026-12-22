//! The screen stream of one device: a persistent WebSocket carrying encoded media in the binary
//! envelope and controls and events as text, fenced to one Runtime Session across reconnects.

mod client;
mod screen_stream;
mod screen_stream_binary_codec;
mod screen_stream_connection_state;
mod screen_stream_mapping;
mod screen_stream_protocol;
mod screen_stream_socket;
#[cfg(test)]
mod tests;

pub use screen_stream::*;
pub use screen_stream_binary_codec::*;
pub use screen_stream_protocol::ScreenStreamProtocol;
pub use screen_stream_socket::{
    ScreenStreamSocket, ScreenStreamSocketFactory, ScreenStreamSocketMessage, SystemScreenStreamSocketFactory,
    WebSocketScreenStreamSocket,
};
