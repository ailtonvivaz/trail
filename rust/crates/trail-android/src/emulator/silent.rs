//! The Emulators that answer nothing for now because this process asked for something that stops
//! their guest and their console, such as saving the quickboot snapshot.

use std::collections::BTreeMap;
use std::sync::{Arc, OnceLock};

use tokio::sync::watch;
use trail_base::OnDrop;

/// Adb serial → AVD name of each silent Emulator. Every reader of the same adb server shares one,
/// so a question about one Emulator never waits for another that cannot answer.
#[derive(Clone, Default)]
pub struct SilentEmulators(Arc<watch::Sender<BTreeMap<String, String>>>);

impl SilentEmulators {
    /// The one of this process.
    pub fn process() -> Self {
        static PROCESS: OnceLock<SilentEmulators> = OnceLock::new();
        PROCESS.get_or_init(Self::default).clone()
    }

    /// The Emulator at `serial` is silent until the returned value is dropped.
    #[must_use]
    pub fn silence(&self, serial: &str, avd_name: &str) -> OnDrop<impl FnOnce() + use<>> {
        self.0.send_modify(|silent| {
            silent.insert(serial.to_owned(), avd_name.to_owned());
        });
        let (emulators, serial) = (self.0.clone(), serial.to_owned());
        OnDrop::new(move || {
            emulators.send_modify(|silent| {
                silent.remove(&serial);
            });
        })
    }

    /// What `question` answers, or the AVD name of the Emulator at `serial` when it is silent or
    /// becomes silent before the answer.
    pub async fn ask<T>(&self, serial: &str, question: impl Future<Output = T>) -> Result<T, String> {
        let mut changes = self.0.subscribe();
        let silent = async {
            loop {
                if let Some(avd_name) = changes.borrow_and_update().get(serial) {
                    return avd_name.clone();
                }
                if changes.changed().await.is_err() {
                    std::future::pending::<()>().await;
                }
            }
        };
        tokio::select! {
            biased;
            avd_name = silent => Err(avd_name),
            answer = question => Ok(answer),
        }
    }
}
