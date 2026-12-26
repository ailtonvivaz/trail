//! The Core Audio objects of a process tap: the tap, the private aggregate device that reads it,
//! the IOProc on that device and the listener on the system's process list.

use std::ffi::CStr;
use std::mem::MaybeUninit;
use std::ptr::{self, NonNull};

use block2::RcBlock;
use dispatch2::DispatchQueue;
use objc2::AnyThread;
use objc2::rc::Retained;
use objc2_core_audio::{
    AudioConvertHostTimeToNanos, AudioDeviceCreateIOProcIDWithBlock, AudioDeviceDestroyIOProcID, AudioDeviceIOProcID,
    AudioDeviceStart, AudioDeviceStop, AudioHardwareCreateAggregateDevice, AudioHardwareCreateProcessTap,
    AudioHardwareDestroyAggregateDevice, AudioHardwareDestroyProcessTap, AudioObjectAddPropertyListenerBlock,
    AudioObjectGetPropertyData, AudioObjectGetPropertyDataSize, AudioObjectPropertyAddress,
    AudioObjectRemovePropertyListenerBlock, AudioObjectSetPropertyData, CATapDescription, CATapMuteBehavior,
    kAudioAggregateDeviceIsPrivateKey, kAudioAggregateDeviceIsStackedKey, kAudioAggregateDeviceNameKey,
    kAudioAggregateDeviceTapAutoStartKey, kAudioAggregateDeviceTapListKey, kAudioAggregateDeviceUIDKey,
    kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyElementMain, kAudioObjectPropertyScopeGlobal,
    kAudioObjectSystemObject, kAudioProcessPropertyIsRunningOutput, kAudioProcessPropertyPID,
    kAudioSubTapDriftCompensationKey, kAudioSubTapUIDKey, kAudioTapPropertyDescription, kAudioTapPropertyFormat,
};
use objc2_core_audio_types::{AudioBuffer, AudioBufferList, AudioStreamBasicDescription, AudioTimeStamp};
use objc2_core_foundation::{CFArray, CFBoolean, CFDictionary, CFString, CFType};
use objc2_foundation::{NSArray, NSNumber, NSString};
use trail_ios_toolchain::native::pooled;

const SYSTEM_OBJECT: u32 = kAudioObjectSystemObject as u32;

fn address(selector: u32) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress {
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain,
    }
}

fn status(value: i32) -> Result<(), i32> {
    if value == 0 { Ok(()) } else { Err(value) }
}

/// The audio process objects of the Mac.
pub fn audio_process_objects() -> Vec<u32> {
    let mut address = address(kAudioHardwarePropertyProcessObjectList);
    let mut size = 0_u32;
    // SAFETY: the address and the size are live locals and there is no qualifier.
    let asked = unsafe {
        AudioObjectGetPropertyDataSize(
            SYSTEM_OBJECT,
            NonNull::from(&mut address),
            0,
            ptr::null(),
            NonNull::from(&mut size),
        )
    };
    if asked != 0 || size == 0 {
        return Vec::new();
    }
    let mut objects = vec![0_u32; size as usize / size_of::<u32>()];
    let Some(data) = NonNull::new(objects.as_mut_ptr()) else { return Vec::new() };
    // SAFETY: the buffer is `size` long and Core Audio stores what it wrote.
    let read = unsafe {
        AudioObjectGetPropertyData(
            SYSTEM_OBJECT,
            NonNull::from(&mut address),
            0,
            ptr::null(),
            NonNull::from(&mut size),
            data.cast(),
        )
    };
    if read != 0 {
        return Vec::new();
    }
    objects.truncate(size as usize / size_of::<u32>());
    objects
}

pub fn audio_process_pid(object: u32) -> Option<i32> {
    let mut address = address(kAudioProcessPropertyPID);
    let mut pid = -1_i32;
    let mut size = size_of::<i32>() as u32;
    // SAFETY: the out value has the property's size.
    let read = unsafe {
        AudioObjectGetPropertyData(
            object,
            NonNull::from(&mut address),
            0,
            ptr::null(),
            NonNull::from(&mut size),
            NonNull::from(&mut pid).cast(),
        )
    };
    (read == 0).then_some(pid)
}

/// Whether the process has its output running. It can be running and quiet.
pub fn audio_process_is_running_output(object: u32) -> bool {
    let mut address = address(kAudioProcessPropertyIsRunningOutput);
    let mut running = 0_u32;
    let mut size = size_of::<u32>() as u32;
    // SAFETY: the out value has the property's size.
    let read = unsafe {
        AudioObjectGetPropertyData(
            object,
            NonNull::from(&mut address),
            0,
            ptr::null(),
            NonNull::from(&mut size),
            NonNull::from(&mut running).cast(),
        )
    };
    read == 0 && running != 0
}

/// What a private, unmuted stereo mixdown tap takes.
pub struct TapDescription(Retained<CATapDescription>);

// SAFETY: the description is built once and only read afterwards, by one owner at a time.
unsafe impl Send for TapDescription {}

impl TapDescription {
    /// `identity` keeps the UUID of an earlier description, so the same tap is updated.
    pub fn new(processes: &[u32], name: &str, identity: Option<&TapDescription>) -> Self {
        pooled(|| {
            let numbers: Vec<_> = processes.iter().map(|object| NSNumber::new_u32(*object)).collect();
            let list = NSArray::from_retained_slice(&numbers);
            // SAFETY: the initializer takes an array of numbers and the setters take these types.
            let description = unsafe {
                let description = CATapDescription::initStereoMixdownOfProcesses(CATapDescription::alloc(), &list);
                if let Some(identity) = identity {
                    description.setUUID(&identity.0.UUID());
                }
                description.setName(&NSString::from_str(name));
                description.setPrivate(true);
                description.setMuteBehavior(CATapMuteBehavior::Unmuted);
                description
            };
            Self(description)
        })
    }

    fn uuid_string(&self) -> String {
        // SAFETY: the description is alive.
        pooled(|| unsafe { self.0.UUID() }.UUIDString().to_string())
    }
}

/// A created tap, destroyed by `destroy`.
pub struct ProcessTap(u32);

/// The linear PCM a tap delivers.
#[derive(Debug, Clone, Copy)]
pub struct TapFormat {
    pub sample_rate: f64,
    pub format_id: u32,
    pub flags: u32,
    pub channels: u32,
    pub bits_per_channel: u32,
}

impl ProcessTap {
    pub fn create(description: &TapDescription) -> Result<Self, i32> {
        let mut tap = 0;
        // SAFETY: the description is alive and the out pointer is a live local.
        status(unsafe { AudioHardwareCreateProcessTap(Some(&description.0), &mut tap) })?;
        Ok(Self(tap))
    }

    pub fn format(&self) -> Result<TapFormat, i32> {
        let mut address = address(kAudioTapPropertyFormat);
        let mut value = MaybeUninit::<AudioStreamBasicDescription>::zeroed();
        let mut size = size_of::<AudioStreamBasicDescription>() as u32;
        // SAFETY: the out value has the property's size.
        status(unsafe {
            AudioObjectGetPropertyData(
                self.0,
                NonNull::from(&mut address),
                0,
                ptr::null(),
                NonNull::from(&mut size),
                NonNull::from(&mut value).cast(),
            )
        })?;
        // SAFETY: the record is plain numbers, zeroed before Core Audio filled it.
        let value = unsafe { value.assume_init() };
        Ok(TapFormat {
            sample_rate: value.mSampleRate,
            format_id: value.mFormatID,
            flags: value.mFormatFlags,
            channels: value.mChannelsPerFrame,
            bits_per_channel: value.mBitsPerChannel,
        })
    }

    /// Asks the tap to take a new description while in use.
    pub fn set_description(&self, description: &TapDescription) -> Result<(), i32> {
        let mut address = address(kAudioTapPropertyDescription);
        let mut value: *const CATapDescription = &*description.0;
        // SAFETY: the property's value is a reference to a description, which outlives the call.
        status(unsafe {
            AudioObjectSetPropertyData(
                self.0,
                NonNull::from(&mut address),
                0,
                ptr::null(),
                size_of::<*const CATapDescription>() as u32,
                NonNull::from(&mut value).cast(),
            )
        })
    }

    pub fn destroy(self) -> Result<(), i32> {
        // SAFETY: the tap was created by this value, which is consumed.
        status(unsafe { AudioHardwareDestroyProcessTap(self.0) })
    }
}

/// A private aggregate device whose only member is one tap.
pub struct Aggregate(u32);

/// What an aggregate is created with besides its tap.
pub struct AggregateOptions<'a> {
    pub name: &'a str,
    pub uid: &'a str,
    /// Set the stacked flag off and compensate the tap's drift.
    pub compensate_drift: bool,
}

fn cf_key(key: &CStr) -> objc2_core_foundation::CFRetained<CFString> {
    CFString::from_str(&key.to_string_lossy())
}

impl Aggregate {
    pub fn create(options: &AggregateOptions<'_>, tap: &TapDescription) -> Result<Self, i32> {
        let yes: &CFType = CFBoolean::new(true);
        let no: &CFType = CFBoolean::new(false);

        let tap_uid = CFString::from_str(&tap.uuid_string());
        let uid_key = cf_key(kAudioSubTapUIDKey);
        let drift_key = cf_key(kAudioSubTapDriftCompensationKey);
        let mut entry_keys: Vec<&CFString> = vec![&uid_key];
        let mut entry_values: Vec<&CFType> = vec![&tap_uid];
        if options.compensate_drift {
            entry_keys.push(&drift_key);
            entry_values.push(yes);
        }
        let entry = CFDictionary::<CFString, CFType>::from_slices(&entry_keys, &entry_values);
        let taps = CFArray::from_objects(&[&*entry]);

        let name_key = cf_key(kAudioAggregateDeviceNameKey);
        let device_uid_key = cf_key(kAudioAggregateDeviceUIDKey);
        let private_key = cf_key(kAudioAggregateDeviceIsPrivateKey);
        let stacked_key = cf_key(kAudioAggregateDeviceIsStackedKey);
        let auto_start_key = cf_key(kAudioAggregateDeviceTapAutoStartKey);
        let list_key = cf_key(kAudioAggregateDeviceTapListKey);
        let name = CFString::from_str(options.name);
        let uid = CFString::from_str(options.uid);
        let mut keys: Vec<&CFString> = vec![&name_key, &device_uid_key, &private_key, &auto_start_key, &list_key];
        let mut values: Vec<&CFType> = vec![&name, &uid, yes, yes, taps.as_opaque()];
        if options.compensate_drift {
            keys.push(&stacked_key);
            values.push(no);
        }
        let description = CFDictionary::<CFString, CFType>::from_slices(&keys, &values);
        let mut device = 0;
        // SAFETY: the dictionary holds what each key asks and the out pointer is a live local.
        status(unsafe { AudioHardwareCreateAggregateDevice(description.as_opaque(), NonNull::from(&mut device)) })?;
        Ok(Self(device))
    }

    pub fn destroy(self) -> Result<(), i32> {
        // SAFETY: the device was created by this value, which is consumed.
        status(unsafe { AudioHardwareDestroyAggregateDevice(self.0) })
    }
}

/// An IOProc on an aggregate, running `deliver` with the input's buffers and the host time of its
/// first sample.
pub struct IoProc {
    device: u32,
    proc_id: AudioDeviceIOProcID,
    _block: RcBlock<IoBlock>,
}

type IoBlock = dyn Fn(
    NonNull<AudioTimeStamp>,
    NonNull<AudioBufferList>,
    NonNull<AudioTimeStamp>,
    NonNull<AudioBufferList>,
    NonNull<AudioTimeStamp>,
);

// SAFETY: the block is only retained and released here; Core Audio runs it on its own queue.
unsafe impl Send for IoProc {}

impl IoProc {
    pub fn create(
        aggregate: &Aggregate,
        queue: &DispatchQueue,
        deliver: impl Fn(&[&[u8]], u64) + Send + 'static,
    ) -> Result<Self, i32> {
        let block = RcBlock::new(
            move |_: NonNull<AudioTimeStamp>,
                  input: NonNull<AudioBufferList>,
                  input_time: NonNull<AudioTimeStamp>,
                  _: NonNull<AudioBufferList>,
                  _: NonNull<AudioTimeStamp>| {
                // SAFETY: Core Audio lends the list, its buffers and the time stamp for the call;
                // the list holds `mNumberBuffers` buffers.
                unsafe {
                    let list = input.as_ptr();
                    let count = (*list).mNumberBuffers as usize;
                    let first: *const AudioBuffer = ptr::addr_of!((*list).mBuffers).cast();
                    let buffers: Vec<&[u8]> = std::slice::from_raw_parts(first, count)
                        .iter()
                        .map(|buffer| {
                            if buffer.mData.is_null() {
                                &[][..]
                            } else {
                                std::slice::from_raw_parts(
                                    buffer.mData.cast::<u8>().cast_const(),
                                    buffer.mDataByteSize as usize,
                                )
                            }
                        })
                        .collect();
                    deliver(&buffers, AudioConvertHostTimeToNanos((*input_time.as_ptr()).mHostTime));
                }
            },
        );
        let mut proc_id: AudioDeviceIOProcID = None;
        // SAFETY: the block has the declared signature and Core Audio copies it.
        status(unsafe {
            AudioDeviceCreateIOProcIDWithBlock(
                NonNull::from(&mut proc_id),
                aggregate.0,
                Some(queue),
                RcBlock::as_ptr(&block),
            )
        })?;
        if proc_id.is_none() {
            return Err(0);
        }
        Ok(Self { device: aggregate.0, proc_id, _block: block })
    }

    pub fn start(&self) -> Result<(), i32> {
        // SAFETY: the IOProc belongs to this device and is alive.
        status(unsafe { AudioDeviceStart(self.device, self.proc_id) })
    }

    pub fn stop(&self) -> Result<(), i32> {
        // SAFETY: as above.
        status(unsafe { AudioDeviceStop(self.device, self.proc_id) })
    }

    pub fn destroy(self) -> Result<(), i32> {
        // SAFETY: the IOProc was created by this value, which is consumed.
        status(unsafe { AudioDeviceDestroyIOProcID(self.device, self.proc_id) })
    }
}

type ListenerBlock = dyn Fn(u32, NonNull<AudioObjectPropertyAddress>);

/// A listener on the system's process-object list.
pub struct ProcessListListener(RcBlock<ListenerBlock>);

// SAFETY: the block is only retained and released here; Core Audio runs it on the queue given.
unsafe impl Send for ProcessListListener {}

impl ProcessListListener {
    pub fn add(queue: &DispatchQueue, changed: impl Fn() + Send + 'static) -> Result<Self, i32> {
        let block: RcBlock<ListenerBlock> =
            RcBlock::new(move |_: u32, _: NonNull<AudioObjectPropertyAddress>| changed());
        let mut address = address(kAudioHardwarePropertyProcessObjectList);
        // SAFETY: the block has the declared signature and Core Audio copies it.
        status(unsafe {
            AudioObjectAddPropertyListenerBlock(
                SYSTEM_OBJECT,
                NonNull::from(&mut address),
                Some(queue),
                RcBlock::as_ptr(&block),
            )
        })?;
        Ok(Self(block))
    }

    pub fn remove(self, queue: &DispatchQueue) -> Result<(), i32> {
        let mut address = address(kAudioHardwarePropertyProcessObjectList);
        // SAFETY: the same block, address and queue that added the listener.
        status(unsafe {
            AudioObjectRemovePropertyListenerBlock(
                SYSTEM_OBJECT,
                NonNull::from(&mut address),
                Some(queue),
                RcBlock::as_ptr(&self.0),
            )
        })
    }
}
