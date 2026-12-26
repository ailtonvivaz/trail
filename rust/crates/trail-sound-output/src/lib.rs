//! An Emulator's sound on this computer's outputs, for the systems where Trail reaches them by
//! itself. What is played, when it is dropped, when an output is opened again and who hears about a
//! change are decided here; a system only opens an output, writes to it and lists them. The same for
//! its inputs, which a device hears as its microphone.
#![forbid(unsafe_code)]

mod followed;
mod microphone;
mod outputs;
mod player;

use trail_logging::{Area, Logger};

pub use followed::{FollowedSoundDevices, SoundDeviceList, SoundDeviceReading};
pub use microphone::{OpenSoundInput, SoundInputAccess, SoundInputFailure, SoundInputMicrophone, SoundInputReading};
pub use outputs::{FollowedSoundOutputs, SoundOutputReading};
pub use player::{
    CHANNELS, FRAME, LEAD, OUTPUT_LAG, OpenSoundOutput, SAMPLE_RATE, SoundOutputRequests, SoundOutputWriter,
    SoundPlayer,
};

static LOG: Logger = Logger::new(Area::Media, "sound-output");
