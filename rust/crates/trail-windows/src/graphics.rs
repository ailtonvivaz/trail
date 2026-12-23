//! What the computer draws with.
#![allow(unsafe_code)]

use std::io;

use windows::Win32::Graphics::Dxgi::{
    CreateDXGIFactory1, DXGI_ADAPTER_FLAG_SOFTWARE, DXGI_ERROR_NOT_FOUND, IDXGIFactory1,
};

/// The vendor and device of the adapter Windows draws with on the processor. Where it is the only one it
/// does not always say that it is software.
const BASIC_RENDER_DRIVER: (u32, u32) = (0x1414, 0x8C);

/// Whether the computer has a GPU. The adapter Windows draws with on the processor is not one.
pub fn has_gpu() -> io::Result<bool> {
    // SAFETY: creates one object of the system, asked for by its own interface.
    let factory: IDXGIFactory1 = unsafe { CreateDXGIFactory1() }?;
    for index in 0.. {
        // SAFETY: a live factory; an index past the last adapter is an error it names.
        let adapter = match unsafe { factory.EnumAdapters1(index) } {
            Ok(adapter) => adapter,
            Err(error) if error.code() == DXGI_ERROR_NOT_FOUND => break,
            Err(error) => return Err(error.into()),
        };
        // SAFETY: a live adapter.
        let description = unsafe { adapter.GetDesc1() }?;
        let is_software = description.Flags & DXGI_ADAPTER_FLAG_SOFTWARE.0 as u32 != 0
            || (description.VendorId, description.DeviceId) == BASIC_RENDER_DRIVER;
        if !is_software {
            return Ok(true);
        }
    }
    Ok(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_computer_says_whether_it_has_a_gpu() {
        has_gpu().unwrap();
    }
}
