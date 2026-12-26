//! The phone's `remoteAXService` byte channel; the protocol above the bytes is the caller's.

use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{Buffering, ThrowingEventSender, ThrowingEventStream, throwing_event_stream};
use trail_ios_device_contracts::{IosDeviceByteTransport, IosDeviceByteTransportFailure, IosDeviceRemoteAxOpening};
use trail_logging::LogValue;

use crate::IdeviceGeneration;
use crate::native::{ByteHandler, NativeByteChannel};
use crate::serial::blocking;

type Incoming = ThrowingEventStream<Vec<u8>, IosDeviceByteTransportFailure>;

#[async_trait]
impl IosDeviceRemoteAxOpening for IdeviceGeneration {
    async fn open_remote_ax(
        &self,
        timeout: Duration,
    ) -> Result<Arc<dyn IosDeviceByteTransport>, IosDeviceByteTransportFailure> {
        let milliseconds = timeout.as_millis().clamp(1, 60_000) as u64;
        let (sender, incoming) = throwing_event_stream(Buffering::Unbounded);
        let received = sender.clone();
        let handler: ByteHandler = Box::new(move |kind, bytes| match kind {
            1 => {
                received.send(bytes);
            }
            2 => received.finish(),
            // The library's own words (an error cause), never payload.
            3 => crate::REMOTE_AX_LOG
                .debug("remote AX channel issue", &[("detail", LogValue::private(String::from_utf8_lossy(&bytes)))]),
            _ => crate::REMOTE_AX_LOG
                .debug("remote AX channel event of unknown kind", &[("kind", LogValue::public(kind))]),
        });
        // The library cancels the service connection attempt at this budget.
        let native = self.native.clone();
        let opened = blocking(move || native.open_remote_ax(milliseconds, handler)).await;
        let Some((channel, json)) = opened else {
            sender.finish();
            return Err(IosDeviceByteTransportFailure::Closed("The physical device session is closed.".into()));
        };
        let Some(channel) = channel else {
            sender.finish();
            return Err(match json {
                Some(json) => failure(&json),
                None => IosDeviceByteTransportFailure::Closed("The physical device library returned nothing.".into()),
            });
        };
        Ok(Arc::new(IdeviceRemoteAxTransport {
            native: Arc::new(channel),
            sender,
            incoming: Mutex::new(Some(incoming)),
        }))
    }
}

struct IdeviceRemoteAxTransport {
    native: Arc<NativeByteChannel>,
    sender: ThrowingEventSender<Vec<u8>, IosDeviceByteTransportFailure>,
    incoming: Mutex<Option<Incoming>>,
}

#[async_trait]
impl IosDeviceByteTransport for IdeviceRemoteAxTransport {
    fn incoming(&self) -> Option<Incoming> {
        self.incoming.lock().unwrap_or_else(PoisonError::into_inner).take()
    }

    async fn write(&self, data: &[u8]) -> Result<(), IosDeviceByteTransportFailure> {
        let native = self.native.clone();
        let data = data.to_vec();
        match blocking(move || native.write(&data)).await {
            None => Err(IosDeviceByteTransportFailure::Closed("The channel is closed.".into())),
            Some(Ok(())) => Ok(()),
            Some(Err(json)) => Err(failure(&json)),
        }
    }

    async fn close(&self) {
        let native = self.native.clone();
        blocking(move || native.close()).await;
        self.sender.finish();
    }
}

/// The failure a `{"code","message"}` reply stands for.
fn failure(json: &[u8]) -> IosDeviceByteTransportFailure {
    let object: serde_json::Value = serde_json::from_slice(json).unwrap_or_default();
    let code = object["code"].as_str().unwrap_or("unknown");
    let message = object["message"].as_str().unwrap_or("");
    match code {
        "service_unavailable" => IosDeviceByteTransportFailure::ServiceUnavailable(message.to_owned()),
        "backpressure" => IosDeviceByteTransportFailure::Backpressure,
        _ if message.is_empty() => IosDeviceByteTransportFailure::Closed(code.to_owned()),
        _ => IosDeviceByteTransportFailure::Closed(format!("{code}: {message}")),
    }
}
