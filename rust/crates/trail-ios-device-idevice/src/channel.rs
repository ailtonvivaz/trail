//! The open event channels of a generation. Each one owns its service connection in the library and is ended by
//! `close()`, which still works after the generation ended.

use std::sync::Arc;

use async_trait::async_trait;
use trail_ios_device_contracts::{
    IosDeviceChannel, IosDeviceChannelEvent, IosDeviceChannelEventHandler, IosDeviceServiceFailure,
    IosDeviceServicesJson,
};

use crate::IdeviceGeneration;
use crate::native::{ChannelHandler, ChannelOpening, NativeChannel, NativeGeneration};
use crate::serial::blocking;
use crate::services::{closed_failure, silent_failure};

struct IdeviceChannel {
    native: Arc<NativeChannel>,
    owner: tokio::runtime::Handle,
}

/// A callback can request a close on the tunnel's runtime. That runtime must finish before the
/// generation releases its write lock, which the channel close needs for reading.
pub(crate) async fn close_on_owner<T: Send + 'static>(
    owner: &tokio::runtime::Handle,
    close: impl FnOnce() -> T + Send + 'static,
) -> Result<T, IosDeviceServiceFailure> {
    match owner.spawn_blocking(close).await {
        Ok(value) => Ok(value),
        Err(error) if error.is_cancelled() => Err(closed_failure()),
        Err(error) => std::panic::resume_unwind(error.into_panic()),
    }
}

#[async_trait]
impl IosDeviceChannel for IdeviceChannel {
    async fn close(&self) -> Result<(), IosDeviceServiceFailure> {
        let native = self.native.clone();
        match close_on_owner(&self.owner, move || native.close()).await? {
            // Closed already: nothing left to end.
            None => Ok(()),
            Some(None) => Err(silent_failure()),
            Some(Some(json)) => IosDeviceServicesJson::decode_ack(&json),
        }
    }
}

impl IdeviceGeneration {
    /// Opens one of the library's event channels. The library call blocks (bounded by the library) and `close`
    /// of the generation waits for it. `missing` is what a reply without a handle says, and `unended` logs an
    /// unreadable open that could not be ended.
    pub(crate) async fn open_event_channel(
        &self,
        events: IosDeviceChannelEventHandler,
        open: impl FnOnce(&NativeGeneration, ChannelHandler) -> ChannelOpening + Send + 'static,
        missing: String,
        unended: impl FnOnce(&IosDeviceServiceFailure) + Send,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        let handler: ChannelHandler = Box::new(move |data| {
            events(
                IosDeviceServicesJson::decode_channel_event(&data)
                    .unwrap_or_else(|| IosDeviceChannelEvent::Issue("unreadable channel event".into())),
            );
        });
        let native = self.native.clone();
        let (channel, json) = blocking(move || open(&native, handler)).await.ok_or_else(closed_failure)?;
        let channel = channel.map(|channel| IdeviceChannel { native: Arc::new(channel), owner: self.owner.clone() });
        let decoded = match json {
            Some(json) => IosDeviceServicesJson::decode_ack(&json),
            None => Err(silent_failure()),
        };
        if let Err(failure) = decoded {
            // Opened but unreadable: end it rather than leave a stream running on the device.
            if let Some(channel) = channel
                && let Err(error) = channel.close().await
            {
                unended(&error);
            }
            return Err(failure);
        }
        match channel {
            Some(channel) => Ok(Arc::new(channel)),
            None => Err(IosDeviceServiceFailure::Other(missing)),
        }
    }
}
