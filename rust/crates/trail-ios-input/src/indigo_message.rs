//! The fields of an Indigo digitizer message that Trail rewrites, by offset.

/// Names the panel in a message SimulatorKit built, and clears the flags that would make the guest
/// read it as a trackpad touch. The second finger record exists only in the longer messages.
pub(crate) fn patch_indigo_message(message: &mut [u8], target: u32) {
    let size = message.len();
    let mut write = |offset: usize, bytes: &[u8]| {
        if let Some(slot) = message.get_mut(offset..offset + bytes.len()) {
            slot.copy_from_slice(bytes);
        }
    };
    write(0x6c, &target.to_le_bytes());
    if size >= 0x110 {
        write(0x10c, &target.to_le_bytes());
    }
    write(0x3a, &[0]);
    write(0x3b, &[0]);
    if size >= 0xdc {
        write(0xda, &[0]);
        write(0xdb, &[0]);
    }
}
