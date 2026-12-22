//! Opens a sampling channel, collects up to `count` samples (or what arrives before `timeout`) and
//! closes it.

use std::future::Future;
use std::sync::Arc;
use std::time::Duration;

use trail_base::{Buffering, event_stream};
use trail_ios_device_contracts::{
    IosDeviceChannel, IosDeviceChannelEvent, IosDeviceChannelEventHandler, IosDeviceServiceFailure,
};
use trail_logging::LogValue;

use crate::IosDeviceToolsLog;

pub struct IosDevicePerformanceSampling;

impl IosDevicePerformanceSampling {
    /// A failure before the first sample is the call's failure; after some samples, what arrived is
    /// the answer. The time limit ends the reading like the device would: with what arrived.
    pub async fn collect<S, E, F, Fut>(
        count: usize,
        timeout: Duration,
        open: F,
        decode: fn(&[u8]) -> Result<S, E>,
    ) -> Result<Vec<S>, IosDeviceServiceFailure>
    where
        S: Send + 'static,
        E: std::error::Error + 'static,
        F: FnOnce(IosDeviceChannelEventHandler) -> Fut,
        Fut: Future<Output = Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure>>,
    {
        let (sender, mut samples) = event_stream::<Result<S, IosDeviceServiceFailure>>(Buffering::Unbounded);
        let channel = open(Arc::new(move |event| match event {
            IosDeviceChannelEvent::Element(data) => match decode(&data) {
                Ok(sample) => {
                    sender.send(Ok(sample));
                }
                Err(error) => {
                    IosDeviceToolsLog::STATE
                        .debug("a performance sample could not be decoded", &[("error", LogValue::error(&error))]);
                    sender.fail(IosDeviceServiceFailure::Other("A sample from the device could not be read.".into()));
                }
            },
            IosDeviceChannelEvent::Ended(Some(failure)) => {
                sender.fail(failure);
            }
            IosDeviceChannelEvent::Ended(None) => {
                sender.finish();
            }
            IosDeviceChannelEvent::Issue(_) => {}
        }))
        .await?;

        let mut collected = Vec::new();
        let mut failure = None;
        let collecting = async {
            while collected.len() < count {
                match samples.next().await {
                    Some(Ok(sample)) => collected.push(sample),
                    Some(Err(error)) => {
                        failure = Some(error);
                        break;
                    }
                    None => break,
                }
            }
        };
        // Running out of time is an ordinary end: the answer is what arrived.
        let _ended_by_time = tokio::time::timeout(timeout, collecting).await.is_err();
        if let Err(error) = channel.close().await {
            IosDeviceToolsLog::STATE.debug(
                "a performance channel did not close cleanly",
                &[("error.type", LogValue::error_type(&error)), ("error", LogValue::error(&error))],
            );
        }
        match failure {
            Some(failure) if collected.is_empty() => Err(failure),
            _ => Ok(collected),
        }
    }
}
