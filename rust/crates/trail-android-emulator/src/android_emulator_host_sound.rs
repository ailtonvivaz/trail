/// Who plays a running Emulator's sound on the host. An Emulator Trail starts has no output of its
/// own: that Trail plays its `streamAudio` on the output the person chose, or nowhere. The Emulator
/// can only choose its output when it starts, and names the Trail that plays it so that no other one
/// does too.
pub struct AndroidEmulatorHostSound;

impl AndroidEmulatorHostSound {
    const OUTPUT: &'static str = "QEMU_AUDIO_DRV";
    const OWNER: &'static str = "TRAIL_SOUND_OWNER";

    /// What an Emulator whose sound `owner` plays is started with, beside this process's own
    /// environment.
    pub(crate) fn environment(owner: &str) -> [(&'static str, &str); 2] {
        [(Self::OUTPUT, "none"), (Self::OWNER, owner)]
    }

    /// The entry in the environment of an Emulator that `owner` started: nobody hears it unless that
    /// Trail plays it.
    pub fn owned_by(owner: &str) -> String {
        format!("{}={owner}", Self::OWNER)
    }
}
