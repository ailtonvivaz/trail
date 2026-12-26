//! Captures, crashes, logs, network, camera, microphone, location, accessibility and settings.

/// A function turning one closed enum into another whose variants have the same names, so a new
/// variant of the source does not compile until it is mapped.
macro_rules! same_names {
    ($visibility:vis fn $name:ident($from:ty) -> $to:ty { $($variant:ident),+ $(,)? }) => {
        $visibility fn $name(source: $from) -> $to {
            type From = $from;
            type To = $to;
            match source {
                $(From::$variant => To::$variant),+
            }
        }
    };
}

mod accessibility;
mod app_data;
mod biometrics;
mod camera;
mod captures;
mod clipboard;
mod crashes;
mod location;
mod logs;
mod microphone;
mod network;
mod network_flows;
mod network_sharing;
mod performance;
mod permissions;
mod react_native;
mod regional;
mod screen_reader;
mod settings;
mod sound_output;

pub use accessibility::*;
pub use app_data::*;
pub use biometrics::*;
pub use camera::*;
pub use captures::*;
pub use clipboard::*;
pub use crashes::*;
pub use location::*;
pub use logs::*;
pub use microphone::*;
pub use network::*;
pub use network_flows::*;
pub use network_sharing::*;
pub use performance::*;
pub use permissions::*;
pub use react_native::*;
pub use regional::*;
pub use screen_reader::*;
pub use settings::*;
pub use sound_output::*;

#[cfg(test)]
mod tests;
