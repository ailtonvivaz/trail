//! The outputs and inputs Windows has, and its word when they change.
#![allow(unsafe_code)]

use windows::Win32::Devices::FunctionDiscovery::PKEY_Device_FriendlyName;
use windows::Win32::Foundation::{ERROR_NOT_FOUND, PROPERTYKEY};
use windows::Win32::Media::Audio::{
    DEVICE_STATE, DEVICE_STATE_ACTIVE, EDataFlow, ERole, IMMDevice, IMMDeviceEnumerator, IMMNotificationClient,
    IMMNotificationClient_Impl, MMDeviceEnumerator, eCapture, eConsole, eRender,
};
use windows::Win32::System::Com::{CLSCTX_ALL, CoCreateInstance, CoTaskMemFree, STGM_READ};
use windows::core::{HSTRING, PCWSTR, Result, implement};

/// Which way the sound of an endpoint goes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Flow {
    Output,
    Input,
}

impl Flow {
    fn system(self) -> EDataFlow {
        match self {
            Self::Output => eRender,
            Self::Input => eCapture,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Endpoint {
    pub(crate) id: String,
    pub(crate) name: String,
}

/// What happened to the endpoints.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Change {
    /// Sound without a chosen endpoint goes to, or comes from, another one now.
    Default,
    /// One came, left or got another name.
    Endpoints,
}

/// The endpoints of one kind. Used and dropped on a thread that is in COM.
pub(crate) struct Endpoints {
    flow: Flow,
    enumerator: IMMDeviceEnumerator,
}

impl Endpoints {
    pub(crate) fn open(flow: Flow) -> Result<Self> {
        // SAFETY: creates one object of a class of the system, asked for by its own interface.
        let enumerator = unsafe { CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)? };
        Ok(Self { flow, enumerator })
    }

    /// The endpoint with this ID; `None` is the computer's current one.
    pub(crate) fn device(&self, id: Option<&str>) -> Result<IMMDevice> {
        // SAFETY: a live enumerator, and the text lives through the call.
        unsafe {
            match id {
                Some(id) => self.enumerator.GetDevice(&HSTRING::from(id)),
                None => self.enumerator.GetDefaultAudioEndpoint(self.flow.system(), eConsole),
            }
        }
    }

    /// Those that work now.
    pub(crate) fn active(&self) -> Result<Vec<Endpoint>> {
        // SAFETY: live objects, and every index is under the count.
        let devices = unsafe {
            let devices = self.enumerator.EnumAudioEndpoints(self.flow.system(), DEVICE_STATE_ACTIVE)?;
            (0..devices.GetCount()?).map(|index| devices.Item(index)).collect::<Result<Vec<_>>>()?
        };
        devices.iter().map(|device| Ok(Endpoint { id: id(device)?, name: name(device)? })).collect()
    }

    pub(crate) fn default_id(&self) -> Result<Option<String>> {
        match self.device(None) {
            Ok(device) => id(&device).map(Some),
            Err(error) if error.code() == ERROR_NOT_FOUND.to_hresult() => Ok(None),
            Err(error) => Err(error),
        }
    }

    /// Calls `changed` on a thread of the system at each change, until what it returns is dropped.
    pub(crate) fn watch(&self, changed: impl Fn(Change) + Send + Sync + 'static) -> Result<EndpointWatch> {
        let client: IMMNotificationClient = Listener { flow: self.flow, changed: Box::new(changed) }.into();
        // SAFETY: live objects; the registration ends before the client does.
        unsafe { self.enumerator.RegisterEndpointNotificationCallback(&client)? };
        Ok(EndpointWatch { enumerator: self.enumerator.clone(), client })
    }
}

fn id(device: &IMMDevice) -> Result<String> {
    // SAFETY: the text is the caller's: it is copied once and freed once.
    unsafe {
        let text = device.GetId()?;
        let id = String::from_utf16_lossy(text.as_wide());
        CoTaskMemFree(Some(text.as_ptr().cast_const().cast()));
        Ok(id)
    }
}

fn name(device: &IMMDevice) -> Result<String> {
    // SAFETY: live objects, and the key lives through the call.
    Ok(unsafe { device.OpenPropertyStore(STGM_READ)?.GetValue(&PKEY_Device_FriendlyName)? }.to_string())
}

pub(crate) struct EndpointWatch {
    enumerator: IMMDeviceEnumerator,
    client: IMMNotificationClient,
}

impl Drop for EndpointWatch {
    fn drop(&mut self) {
        // SAFETY: ends the registration this value stands for. It fails only when there is none.
        let _ = unsafe { self.enumerator.UnregisterEndpointNotificationCallback(&self.client) };
    }
}

#[implement(IMMNotificationClient)]
struct Listener {
    flow: Flow,
    changed: Box<dyn Fn(Change) + Send + Sync>,
}

impl IMMNotificationClient_Impl for Listener_Impl {
    fn OnDeviceStateChanged(&self, _device: &PCWSTR, _state: DEVICE_STATE) -> Result<()> {
        (self.changed)(Change::Endpoints);
        Ok(())
    }

    fn OnDeviceAdded(&self, _device: &PCWSTR) -> Result<()> {
        (self.changed)(Change::Endpoints);
        Ok(())
    }

    fn OnDeviceRemoved(&self, _device: &PCWSTR) -> Result<()> {
        (self.changed)(Change::Endpoints);
        Ok(())
    }

    fn OnDefaultDeviceChanged(&self, flow: EDataFlow, role: ERole, _device: &PCWSTR) -> Result<()> {
        if flow == self.flow.system() && role == eConsole {
            (self.changed)(Change::Default);
        }
        Ok(())
    }

    fn OnPropertyValueChanged(&self, _device: &PCWSTR, key: &PROPERTYKEY) -> Result<()> {
        if *key == PKEY_Device_FriendlyName {
            (self.changed)(Change::Endpoints);
        }
        Ok(())
    }
}
