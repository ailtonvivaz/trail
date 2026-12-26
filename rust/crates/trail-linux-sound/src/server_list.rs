//! A list of the sound server's devices, read again when the server says they changed.

use std::io;
use std::time::Duration;

use pulseaudio::protocol::{ProtocolError, SubscriptionMask};
use trail_sound_output::SoundDeviceList;

use crate::connection::{Connection, connect};

pub(crate) struct ServerList<F> {
    events: Connection,
    /// Apart from the events, whose messages would come between a question and its answer.
    questions: Connection,
    read: F,
}

impl<F> ServerList<F> {
    /// `devices` are what the list holds; the server's own events, such as another default, come
    /// with them.
    pub(crate) fn open<R: 'static>(devices: SubscriptionMask, read: F) -> io::Result<Box<dyn SoundDeviceList<R>>>
    where
        F: FnMut(&mut Connection) -> Result<R, ProtocolError> + 'static,
    {
        let connect = || Connection::open(connect()?);
        let mut events = connect().map_err(io::Error::other)?;
        events.subscribe(devices | SubscriptionMask::SERVER).map_err(io::Error::other)?;
        Ok(Box::new(Self { events, questions: connect().map_err(io::Error::other)?, read }))
    }
}

impl<R, F> SoundDeviceList<R> for ServerList<F>
where
    F: FnMut(&mut Connection) -> Result<R, ProtocolError>,
{
    fn read(&mut self) -> io::Result<R> {
        (self.read)(&mut self.questions).map_err(io::Error::other)
    }

    fn changed(&mut self, wait: Duration) -> io::Result<bool> {
        Ok(self.events.next(wait).map_err(io::Error::other)?.is_some())
    }
}
