use std::io;
use std::sync::mpsc::{self, RecvTimeoutError};
use std::time::Duration;

use trail_sound_output::SoundDeviceList;
use trail_windows::ComApartment;

use crate::endpoints::{Endpoint, EndpointWatch, Endpoints, Flow};

/// The computer's endpoints of one kind, and the system's notifications about them. `make` gives a
/// reading of those that work now and the ID of the default one.
/// The fields are dropped in order: COM is left last.
pub(crate) struct SystemDevices<R> {
    make: fn(Vec<Endpoint>, Option<String>) -> R,
    changes: mpsc::Receiver<()>,
    _watch: EndpointWatch,
    endpoints: Endpoints,
    _apartment: ComApartment,
}

impl<R> SystemDevices<R> {
    pub(crate) fn open(flow: Flow, make: fn(Vec<Endpoint>, Option<String>) -> R) -> io::Result<Self> {
        let apartment = ComApartment::enter()?;
        let endpoints = Endpoints::open(flow)?;
        let (changed, changes) = mpsc::channel();
        let watch = endpoints.watch(move |_| {
            // Only a list that is ending does not hear it.
            let _ = changed.send(());
        })?;
        Ok(Self { make, changes, _watch: watch, endpoints, _apartment: apartment })
    }
}

impl<R> SoundDeviceList<R> for SystemDevices<R> {
    fn read(&mut self) -> io::Result<R> {
        Ok((self.make)(self.endpoints.active()?, self.endpoints.default_id()?))
    }

    fn changed(&mut self, wait: Duration) -> io::Result<bool> {
        match self.changes.recv_timeout(wait) {
            Ok(()) => Ok(true),
            Err(RecvTimeoutError::Timeout) => Ok(false),
            Err(error @ RecvTimeoutError::Disconnected) => Err(io::Error::other(error)),
        }
    }
}
