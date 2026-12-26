use tokio::sync::mpsc;

type Work = Box<dyn FnOnce() + Send>;

/// Runs work in order, off the thread that hands it over; what was queued still runs after the
/// queue is dropped.
pub(crate) struct SerialQueue(mpsc::UnboundedSender<Work>);

impl SerialQueue {
    /// Must be called inside the async runtime.
    pub fn new(_label: &'static str) -> Self {
        let (sender, mut work) = mpsc::unbounded_channel::<Work>();
        tokio::task::spawn_blocking(move || {
            while let Some(work) = work.blocking_recv() {
                work();
            }
        });
        Self(sender)
    }

    pub fn exec_async(&self, work: impl FnOnce() + Send + 'static) {
        // Fails only when the runtime is shutting down, with nobody left to hear the sound.
        let _ = self.0.send(Box::new(work));
    }
}
