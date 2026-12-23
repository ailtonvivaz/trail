//! Plays an Emulator's sound on the host, on the output the person chose or nowhere.

mod android_emulator_sound_output_provider;
mod sound_output_meter;

pub use android_emulator_sound_output_provider::*;
use sound_output_meter::SoundOutputMeter;
