//! The configuration-service actions the typed settings read does not carry (generic CoreDevice
//! invoke): the Increase Contrast getter and the VoiceOver getter/setter. Formats proven on an
//! iPhone: each action takes and answers a plist whose single key holds `{enabled: Bool}`.
//!
//! Reached through `IosCoreDeviceInvoking`: a connection whose services do not offer it answers
//! `Unsupported`.

use std::io::Cursor;
use std::sync::Arc;

use plist::{Dictionary, Value};
use trail_base::capability_of;

use crate::{
    IosCoreDeviceInvoking, IosDeviceServiceFailure, IosDeviceServiceName, IosDeviceServices, IosDeviceSharedReads,
};

/// One action of the configuration service: its name, and the key of its plist.
struct Action {
    name: &'static str,
    key: &'static str,
}

const GET_INCREASE_CONTRAST: Action = Action { name: "getdeviceincreasecontrast", key: "increaseContrast" };
const SET_INCREASE_CONTRAST: Action = Action { name: "setdeviceincreasecontrast", key: "increaseContrast" };
const GET_VOICE_OVER: Action = Action { name: "getvoiceover", key: "voiceOverConfiguration" };
const SET_VOICE_OVER: Action = Action { name: "setvoiceover", key: "voiceOverConfiguration" };

impl Action {
    fn identifier(&self) -> String {
        format!("{}{}", IosDeviceConfigurationActions::ACTION_PREFIX, self.name)
    }
}

pub struct IosDeviceConfigurationActions;

impl IosDeviceConfigurationActions {
    pub const ACTION_PREFIX: &'static str = "com.apple.coredevice.action.";

    pub async fn increase_contrast(services: &Arc<dyn IosDeviceServices>) -> Result<bool, IosDeviceServiceFailure> {
        read(&GET_INCREASE_CONTRAST, services).await
    }

    pub async fn set_increase_contrast(
        enabled: bool,
        services: &Arc<dyn IosDeviceServices>,
    ) -> Result<(), IosDeviceServiceFailure> {
        write(&SET_INCREASE_CONTRAST, enabled, services).await
    }

    pub async fn voice_over_enabled(services: &Arc<dyn IosDeviceServices>) -> Result<bool, IosDeviceServiceFailure> {
        read(&GET_VOICE_OVER, services).await
    }

    pub async fn set_voice_over(
        enabled: bool,
        services: &Arc<dyn IosDeviceServices>,
    ) -> Result<(), IosDeviceServiceFailure> {
        write(&SET_VOICE_OVER, enabled, services).await
    }

    pub fn encode(value: Dictionary) -> Result<Vec<u8>, IosDeviceServiceFailure> {
        let mut data = Vec::new();
        Value::Dictionary(value)
            .to_writer_xml(&mut data)
            .map_err(|_| IosDeviceServiceFailure::Rejected("The configuration request could not be encoded.".into()))?;
        Ok(data)
    }

    pub fn decode_enabled(data: &[u8], key: &str) -> Result<bool, IosDeviceServiceFailure> {
        let object = Value::from_reader(Cursor::new(data))
            .map_err(|_| IosDeviceServiceFailure::Other("The configuration answer could not be read.".into()))?;
        object
            .as_dictionary()
            .and_then(|root| root.get(key))
            .and_then(Value::as_dictionary)
            .and_then(|inner| inner.get("enabled"))
            .and_then(flag)
            .ok_or_else(|| IosDeviceServiceFailure::Other("The configuration answer has an unexpected shape.".into()))
    }
}

/// A plist boolean, or the number 0 or 1.
fn flag(value: &Value) -> Option<bool> {
    value.as_boolean().or_else(|| match value.as_unsigned_integer() {
        Some(0) => Some(false),
        Some(1) => Some(true),
        _ => None,
    })
}

fn invoker(services: &Arc<dyn IosDeviceServices>) -> Result<Arc<dyn IosCoreDeviceInvoking>, IosDeviceServiceFailure> {
    capability_of::<dyn IosCoreDeviceInvoking, _>(&IosDeviceSharedReads::base_of(services)).ok_or_else(|| {
        IosDeviceServiceFailure::Unsupported("This device connection has no generic CoreDevice invoke.".into())
    })
}

async fn read(action: &Action, services: &Arc<dyn IosDeviceServices>) -> Result<bool, IosDeviceServiceFailure> {
    let invoker = invoker(services)?;
    let input = IosDeviceConfigurationActions::encode(Dictionary::new())?;
    let answer = invoker.invoke(IosDeviceServiceName::CONFIGURATION, None, Some(&action.identifier()), &input).await?;
    IosDeviceConfigurationActions::decode_enabled(&answer, action.key)
}

async fn write(
    action: &Action,
    enabled: bool,
    services: &Arc<dyn IosDeviceServices>,
) -> Result<(), IosDeviceServiceFailure> {
    let invoker = invoker(services)?;
    let mut setting = Dictionary::new();
    setting.insert("enabled".into(), Value::Boolean(enabled));
    let mut input = Dictionary::new();
    input.insert(action.key.into(), Value::Dictionary(setting));
    let input = IosDeviceConfigurationActions::encode(input)?;
    invoker.invoke(IosDeviceServiceName::CONFIGURATION, None, Some(&action.identifier()), &input).await?;
    Ok(())
}
