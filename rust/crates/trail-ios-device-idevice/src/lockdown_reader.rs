//! The lockdown reads over the library: idevice opens the lockdown TLS session with the pairing record usbmuxd
//! holds. Every library call blocks (bounded to 10 s by the library).

use async_trait::async_trait;
use trail_device::DeviceTransport;
use trail_ios_device_link::{
    IosDdiStatus, IosDdiStatusJson, IosDdiStatusReading, IosDeviceRestarting, IosLockdownFailure, IosLockdownJson,
    IosLockdownReading, IosLockdownValues, IosRestartJson, IosWirelessEnabling, IosWirelessState,
    IosWirelessStateReading, IosWirelessSwitches, IosWirelessSwitchesJson,
};

use crate::serial::blocking;
use crate::{TrailIdeviceLibrary, native};

#[derive(Debug, Clone, Copy, Default)]
pub struct IdeviceLockdownReader;

impl IdeviceLockdownReader {
    /// One lockdown read over `transport` (the device's active transport: USB wins when both are present).
    /// It blocks and runs its own runtime: never call it on an async worker, which would end the process.
    pub fn call_library(udid: &str, transport: DeviceTransport) -> Option<Vec<u8>> {
        native::lockdown_values_json(udid, TrailIdeviceLibrary::transport_code(transport))
    }

    async fn read(
        udid: &str,
        transport: DeviceTransport,
        call: fn(&str, u32) -> Option<Vec<u8>>,
    ) -> Result<Vec<u8>, IosLockdownFailure> {
        if !TrailIdeviceLibrary::is_compatible() {
            return Err(IosLockdownFailure::Other("The physical device library has an unexpected version.".into()));
        }
        let udid = udid.to_owned();
        let code = TrailIdeviceLibrary::transport_code(transport);
        blocking(move || call(&udid, code))
            .await
            .ok_or_else(|| IosLockdownFailure::Other("The physical device library returned nothing.".into()))
    }
}

#[async_trait]
impl IosLockdownReading for IdeviceLockdownReader {
    async fn read_values(
        &self,
        udid: &str,
        transport: DeviceTransport,
    ) -> Result<IosLockdownValues, IosLockdownFailure> {
        IosLockdownJson::decode(&Self::read(udid, transport, native::lockdown_values_json).await?)
    }
}

#[async_trait]
impl IosDeviceRestarting for IdeviceLockdownReader {
    async fn restart(&self, udid: &str, transport: DeviceTransport) -> Result<(), IosLockdownFailure> {
        IosRestartJson::decode(&Self::read(udid, transport, native::restart_json).await?)
    }
}

#[async_trait]
impl IosWirelessEnabling for IdeviceLockdownReader {
    async fn enable_wireless(
        &self,
        udid: &str,
        transport: DeviceTransport,
    ) -> Result<IosWirelessSwitches, IosLockdownFailure> {
        IosWirelessSwitchesJson::decode(&Self::read(udid, transport, native::lockdown_enable_wifi_json).await?)
    }
}

#[async_trait]
impl IosDdiStatusReading for IdeviceLockdownReader {
    async fn read_status(&self, udid: &str, transport: DeviceTransport) -> Result<IosDdiStatus, IosLockdownFailure> {
        IosDdiStatusJson::decode(&Self::read(udid, transport, native::ddi_status_json).await?)
    }
}

#[async_trait]
impl IosWirelessStateReading for IdeviceLockdownReader {
    /// The Wi-Fi switches as the lockdown values read them: a read, never a write.
    async fn read_wireless_state(
        &self,
        udid: &str,
        transport: DeviceTransport,
    ) -> Result<IosWirelessState, IosLockdownFailure> {
        let values = self.read_values(udid, transport).await?;
        Ok(IosWirelessState { connections_enabled: values.wifi_connections_enabled })
    }
}
