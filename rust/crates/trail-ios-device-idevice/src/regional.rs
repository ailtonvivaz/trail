//! Language, region and time zone over lockdown. The calls take the UDID and the generation's transport, not the
//! generation's handle, so they take no turn; the library bounds each one.

use async_trait::async_trait;
use trail_ios_device_contracts::{
    IosDeviceRegionalJson, IosDeviceRegionalServices, IosDeviceRegionalValues, IosDeviceServiceFailure,
};

use crate::serial::blocking;
use crate::{IdeviceGeneration, TrailIdeviceLibrary, native};

fn nothing() -> IosDeviceServiceFailure {
    IosDeviceServiceFailure::Unavailable("The physical device library returned nothing.".into())
}

#[async_trait]
impl IosDeviceRegionalServices for IdeviceGeneration {
    async fn read_regional(&self) -> Result<IosDeviceRegionalValues, IosDeviceServiceFailure> {
        let udid = self.udid.clone();
        let transport = TrailIdeviceLibrary::transport_code(self.info.transport);
        let json = blocking(move || native::lockdown_regional_json(&udid, transport)).await.ok_or_else(nothing)?;
        IosDeviceRegionalJson::decode_values(&json)
    }

    async fn write_regional(
        &self,
        language: Option<&str>,
        locale: Option<&str>,
    ) -> Result<(), IosDeviceServiceFailure> {
        let udid = self.udid.clone();
        let transport = TrailIdeviceLibrary::transport_code(self.info.transport);
        let language = language.map(str::to_owned);
        let locale = locale.map(str::to_owned);
        let json = blocking(move || {
            native::lockdown_regional_set_json(&udid, transport, language.as_deref(), locale.as_deref())
        })
        .await
        .ok_or_else(nothing)?;
        IosDeviceRegionalJson::decode_ack(&json)
    }
}
