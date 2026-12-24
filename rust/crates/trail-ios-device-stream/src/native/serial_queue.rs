use dispatch2::{DispatchQueue, DispatchRetained};

/// Runs work in order, off the thread that hands it over.
pub(crate) struct SerialQueue(DispatchRetained<DispatchQueue>);

impl SerialQueue {
    pub fn new(label: &'static str) -> Self {
        Self(DispatchQueue::new(label, None))
    }

    pub fn exec_async(&self, work: impl FnOnce() + Send + 'static) {
        self.0.exec_async(work);
    }
}
