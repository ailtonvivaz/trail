//! The USB devices plugged in now, and whose driver Windows gave them.
#![allow(unsafe_code)]

use std::io;

use windows_sys::Win32::Devices::DeviceAndDriverInstallation::{
    CM_GETIDLIST_FILTER_ENUMERATOR, CM_GETIDLIST_FILTER_PRESENT, CM_Get_DevNode_PropertyW, CM_Get_Device_ID_List_SizeW,
    CM_Get_Device_ID_ListW, CM_LOCATE_DEVNODE_NORMAL, CM_Locate_DevNodeW, CR_BUFFER_SMALL, CR_SUCCESS,
};
use windows_sys::Win32::Devices::Properties::DEVPKEY_Device_DriverProvider;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UsbDevice {
    pub vendor: u16,
    pub product: u16,
    /// Who made the driver in use; `None` when there is none.
    pub driver_provider: Option<String>,
}

/// The devices plugged in, one entry each: the functions of one device are not listed apart.
pub fn usb_devices() -> io::Result<Vec<UsbDevice>> {
    Ok(present_ids()?
        .iter()
        .filter_map(|id| {
            let (vendor, product) = numbers(&String::from_utf16_lossy(id))?;
            Some(UsbDevice { vendor, product, driver_provider: driver_provider(id) })
        })
        .collect())
}

/// The ids of what is plugged in, each ending in zero.
fn present_ids() -> io::Result<Vec<Vec<u16>>> {
    let bus: Vec<u16> = "USB\0".encode_utf16().collect();
    let flags = CM_GETIDLIST_FILTER_ENUMERATOR | CM_GETIDLIST_FILTER_PRESENT;
    // A device plugged in between the two calls makes the list too small: ask again.
    for _ in 0..5 {
        let mut length = 0;
        // SAFETY: the filter ends in zero and the length is written in place.
        let status = unsafe { CM_Get_Device_ID_List_SizeW(&mut length, bus.as_ptr(), flags) };
        if status != CR_SUCCESS {
            return Err(failed(status));
        }
        let mut list = vec![0u16; length as usize];
        // SAFETY: the list has the length it says.
        let status = unsafe { CM_Get_Device_ID_ListW(bus.as_ptr(), list.as_mut_ptr(), length, flags) };
        match status {
            CR_SUCCESS => {
                let ids = list.split(|unit| *unit == 0).filter(|id| !id.is_empty());
                return Ok(ids.map(|id| id.iter().copied().chain([0]).collect()).collect());
            }
            CR_BUFFER_SMALL => {}
            status => return Err(failed(status)),
        }
    }
    Err(failed(CR_BUFFER_SMALL))
}

/// `id` ends in zero.
fn driver_provider(id: &[u16]) -> Option<String> {
    let mut node = 0;
    // SAFETY: the id ends in zero and the node is written in place.
    if unsafe { CM_Locate_DevNodeW(&mut node, id.as_ptr(), CM_LOCATE_DEVNODE_NORMAL) } != CR_SUCCESS {
        return None;
    }
    let mut text = [0u16; 256];
    let (mut kind, mut bytes) = (0, size_of_val(&text) as u32);
    // SAFETY: the buffer has the size it says, in bytes; the rest is written in place.
    let status = unsafe {
        CM_Get_DevNode_PropertyW(
            node,
            &DEVPKEY_Device_DriverProvider,
            &mut kind,
            text.as_mut_ptr().cast(),
            &mut bytes,
            0,
        )
    };
    if status != CR_SUCCESS {
        return None;
    }
    let text = text.split(|unit| *unit == 0).next().unwrap_or_default();
    Some(String::from_utf16_lossy(text)).filter(|text| !text.is_empty())
}

/// The vendor and product of `USB\VID_05AC&PID_12A8\...`; `None` for a hub's root and for one
/// function of a device (`&MI_00`).
fn numbers(id: &str) -> Option<(u16, u16)> {
    let name = id.split('\\').nth(1)?.to_ascii_uppercase();
    if name.contains("&MI_") {
        return None;
    }
    let number = |mark: &str| {
        let digits = name.split('&').find_map(|part| part.strip_prefix(mark))?;
        u16::from_str_radix(digits, 16).ok()
    };
    Some((number("VID_")?, number("PID_")?))
}

fn failed(status: u32) -> io::Error {
    io::Error::other(format!("the USB devices could not be listed (configuration manager error {status})"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_id_names_one_device_and_not_its_functions() {
        assert_eq!(numbers("USB\\VID_05AC&PID_12A8\\TESTSERIAL01"), Some((0x05AC, 0x12A8)));
        assert_eq!(numbers("USB\\vid_05ac&pid_12ab&rev_1504\\1"), Some((0x05AC, 0x12AB)));
        assert_eq!(numbers("USB\\VID_05AC&PID_12A8&MI_01\\6&1"), None);
        assert_eq!(numbers("USB\\ROOT_HUB30\\4&1"), None);
        assert_eq!(numbers("USB"), None);
    }

    #[test]
    fn the_devices_plugged_in_can_be_listed() {
        usb_devices().unwrap();
    }
}
