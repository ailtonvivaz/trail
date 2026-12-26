//! Core Audio object properties. Reading them never touches audio, so it never asks for
//! microphone access.

use std::collections::HashMap;
use std::ffi::c_void;
use std::mem::size_of;
use std::ptr::NonNull;

use block2::RcBlock;
use dispatch2::{DispatchQueue, DispatchRetained};
use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2_core_audio::{
    AudioObjectAddPropertyListenerBlock, AudioObjectGetPropertyData, AudioObjectGetPropertyDataSize,
    AudioObjectHasProperty, AudioObjectID, AudioObjectPropertyAddress, AudioObjectRemovePropertyListenerBlock,
    kAudioDevicePropertyDeviceUID, kAudioDevicePropertyStreams, kAudioDevicePropertyTransportType,
    kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE, kAudioHardwareBadDeviceError,
    kAudioHardwareBadPropertySizeError, kAudioHardwarePropertyDefaultInputDevice,
    kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices,
    kAudioHardwarePropertyTranslateUIDToDevice, kAudioObjectPropertyElementMain, kAudioObjectPropertyName,
    kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput,
    kAudioObjectSystemObject, kAudioObjectUnknown,
};
use objc2_core_foundation::{CFRetained, CFString};
use objc2_foundation::{NSArray, NSDictionary, NSNumber, NSString};
use trail_ios_toolchain::native::pooled;
use trail_logging::LogValue;

use crate::LOG;

pub(crate) const SYSTEM_OBJECT: AudioObjectID = kAudioObjectSystemObject as AudioObjectID;
pub(crate) const UNKNOWN_OBJECT: AudioObjectID = kAudioObjectUnknown;
pub(crate) const BAD_DEVICE_STATUS: i32 = kAudioHardwareBadDeviceError;
pub(crate) const BAD_SIZE_STATUS: i32 = kAudioHardwareBadPropertySizeError;

pub(crate) fn check(status: i32) -> Result<(), i32> {
    if status == 0 { Ok(()) } else { Err(status) }
}

pub(crate) const fn address(selector: u32) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress {
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain,
    }
}

pub(crate) const fn input_address(selector: u32) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress {
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeInput,
        mElement: kAudioObjectPropertyElementMain,
    }
}

const fn output_address(selector: u32) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress {
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain,
    }
}

pub(crate) fn property_size(object: AudioObjectID, mut address: AudioObjectPropertyAddress) -> Result<u32, i32> {
    let mut size = 0_u32;
    // SAFETY: the address and the size live through the call; there is no qualifier.
    let status = unsafe {
        AudioObjectGetPropertyDataSize(
            object,
            NonNull::from(&mut address),
            0,
            std::ptr::null(),
            NonNull::from(&mut size),
        )
    };
    check(status).map(|()| size)
}

/// A property that is one `u32` (an object id, a process id, a flag).
pub(crate) fn property_u32(object: AudioObjectID, mut address: AudioObjectPropertyAddress) -> Result<u32, i32> {
    let mut value = 0_u32;
    let mut size = size_of::<u32>() as u32;
    // SAFETY: the buffer is `size` bytes long and lives through the call.
    let status = unsafe {
        AudioObjectGetPropertyData(
            object,
            NonNull::from(&mut address),
            0,
            std::ptr::null(),
            NonNull::from(&mut size),
            NonNull::from(&mut value).cast(),
        )
    };
    check(status).map(|()| value)
}

/// A property that is a list of object ids.
pub(crate) fn property_ids(object: AudioObjectID, mut address: AudioObjectPropertyAddress) -> Result<Vec<u32>, i32> {
    let mut size = property_size(object, address)?;
    if !(size as usize).is_multiple_of(size_of::<u32>()) {
        return Err(BAD_SIZE_STATUS);
    }
    let mut ids = vec![0_u32; size as usize / size_of::<u32>()];
    if ids.is_empty() {
        return Ok(ids);
    }
    // SAFETY: the buffer is `size` bytes long; Core Audio writes at most that and stores what it
    // wrote.
    let status = unsafe {
        AudioObjectGetPropertyData(
            object,
            NonNull::from(&mut address),
            0,
            std::ptr::null(),
            NonNull::from(&mut size),
            NonNull::from(ids.as_mut_slice()).cast(),
        )
    };
    check(status)?;
    ids.truncate(size as usize / size_of::<u32>());
    Ok(ids)
}

fn property_string(object: AudioObjectID, selector: u32) -> Option<String> {
    let mut address = address(selector);
    let mut value: *mut CFString = std::ptr::null_mut();
    let mut size = size_of::<*mut CFString>() as u32;
    // SAFETY: the property is a CFString reference, written into a pointer of `size` bytes.
    let status = unsafe {
        AudioObjectGetPropertyData(
            object,
            NonNull::from(&mut address),
            0,
            std::ptr::null(),
            NonNull::from(&mut size),
            NonNull::from(&mut value).cast(),
        )
    };
    if status != 0 {
        return None;
    }
    // SAFETY: a successful read hands the caller one reference to release.
    NonNull::new(value).map(|value| unsafe { CFRetained::from_raw(value) }.to_string())
}

/// The loaded device with `uid`.
pub(crate) fn device_for_uid(uid: &str) -> Option<u32> {
    let uid = CFString::from_str(uid);
    let pointer: *const CFString = &*uid;
    let mut address = address(kAudioHardwarePropertyTranslateUIDToDevice);
    let mut device = UNKNOWN_OBJECT;
    let mut size = size_of::<AudioObjectID>() as u32;
    // SAFETY: the qualifier is one CFString reference, alive through the call, and the output is
    // one object id.
    let status = unsafe {
        AudioObjectGetPropertyData(
            SYSTEM_OBJECT,
            NonNull::from(&mut address),
            size_of::<*const CFString>() as u32,
            (&raw const pointer).cast::<c_void>(),
            NonNull::from(&mut size),
            NonNull::from(&mut device).cast(),
        )
    };
    (status == 0 && device != UNKNOWN_OBJECT).then_some(device)
}

pub(crate) fn audio_devices() -> Vec<u32> {
    property_ids(SYSTEM_OBJECT, address(kAudioHardwarePropertyDevices)).unwrap_or_else(|status| {
        LOG.debug("Could not list the Mac's audio devices", &[("status", LogValue::public(status))]);
        Vec::new()
    })
}

pub(crate) fn default_input_device() -> Result<Option<u32>, i32> {
    default_device(kAudioHardwarePropertyDefaultInputDevice)
}

pub(crate) fn default_output_device() -> Result<Option<u32>, i32> {
    default_device(kAudioHardwarePropertyDefaultOutputDevice)
}

fn default_device(selector: u32) -> Result<Option<u32>, i32> {
    let device = property_u32(SYSTEM_OBJECT, address(selector))?;
    Ok((device != UNKNOWN_OBJECT).then_some(device))
}

pub(crate) fn has_input(device: u32) -> bool {
    property_size(device, input_address(kAudioDevicePropertyStreams)).is_ok_and(|size| size > 0)
}

pub(crate) fn has_output(device: u32) -> bool {
    property_size(device, output_address(kAudioDevicePropertyStreams)).is_ok_and(|size| size > 0)
}

pub(crate) fn is_bluetooth(device: u32) -> bool {
    property_u32(device, address(kAudioDevicePropertyTransportType)).is_ok_and(|transport| {
        transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    })
}

pub(crate) fn has_property(object: AudioObjectID, selector: u32) -> bool {
    let mut address = address(selector);
    // SAFETY: the address lives through the call.
    unsafe { AudioObjectHasProperty(object, NonNull::from(&mut address)) }
}

/// A property that is a list of dictionaries of numbers.
pub(crate) fn property_numbers(object: AudioObjectID, selector: u32) -> Result<Vec<HashMap<String, f64>>, i32> {
    let mut address = address(selector);
    let mut value: *mut AnyObject = std::ptr::null_mut();
    let mut size = size_of::<*mut AnyObject>() as u32;
    // SAFETY: the property is one Core Foundation reference, written into a pointer of `size` bytes.
    let status = unsafe {
        AudioObjectGetPropertyData(
            object,
            NonNull::from(&mut address),
            0,
            std::ptr::null(),
            NonNull::from(&mut size),
            NonNull::from(&mut value).cast(),
        )
    };
    check(status)?;
    pooled(|| {
        // SAFETY: a successful read hands the caller one reference to release, and a property list
        // is bridged to its Foundation class.
        let list = unsafe { Retained::from_raw(value) }.ok_or(BAD_SIZE_STATUS)?;
        let list = list.downcast_ref::<NSArray>().ok_or(BAD_SIZE_STATUS)?;
        Ok(list.iter().filter_map(|entry| numbers(entry.downcast_ref::<NSDictionary>()?)).collect())
    })
}

/// `None` when a key is not a string or a value is not a number.
fn numbers(entry: &NSDictionary) -> Option<HashMap<String, f64>> {
    let keys = entry.allKeys();
    keys.iter()
        .map(|key| {
            let value = entry.objectForKey(&key)?;
            Some((key.downcast_ref::<NSString>()?.to_string(), value.downcast_ref::<NSNumber>()?.as_f64()))
        })
        .collect()
}

pub(crate) fn device_uid(device: u32) -> Option<String> {
    property_string(device, kAudioDevicePropertyDeviceUID)
}

pub(crate) fn device_name(device: u32) -> Option<String> {
    property_string(device, kAudioObjectPropertyName)
}

/// A property listener, removed when dropped.
pub(crate) struct PropertyListener {
    object: AudioObjectID,
    address: AudioObjectPropertyAddress,
    queue: DispatchRetained<DispatchQueue>,
    block: RcBlock<dyn Fn(u32, NonNull<AudioObjectPropertyAddress>)>,
}

// SAFETY: the block is never invoked or changed from here, only handed back to Core Audio to
// remove it, and its closure is `Send + Sync`.
unsafe impl Send for PropertyListener {}

impl PropertyListener {
    pub(crate) fn add(
        object: AudioObjectID,
        mut address: AudioObjectPropertyAddress,
        queue: &DispatchRetained<DispatchQueue>,
        changed: impl Fn() + Send + Sync + 'static,
    ) -> Result<Self, i32> {
        let block = RcBlock::new(move |_count: u32, _addresses: NonNull<AudioObjectPropertyAddress>| changed());
        // SAFETY: the address lives through the call and Core Audio copies the block.
        let status = unsafe {
            AudioObjectAddPropertyListenerBlock(
                object,
                NonNull::from(&mut address),
                Some(queue),
                RcBlock::as_ptr(&block),
            )
        };
        check(status)?;
        Ok(Self { object, address, queue: queue.clone(), block })
    }
}

impl Drop for PropertyListener {
    fn drop(&mut self) {
        // SAFETY: the same object, address, queue and block the listener was added with.
        let status = unsafe {
            AudioObjectRemovePropertyListenerBlock(
                self.object,
                NonNull::from(&mut self.address),
                Some(&self.queue),
                RcBlock::as_ptr(&self.block),
            )
        };
        if status != 0 {
            LOG.debug("Could not remove a Core Audio listener", &[("status", LogValue::public(status))]);
        }
    }
}
