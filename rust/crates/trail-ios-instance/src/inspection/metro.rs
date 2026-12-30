//! Metro is an explicit use of the same local port already granted to this
//! build. A driver's hello grants access, then a completed load identifies it.
use crate::{Inner, channel::hex};
use serde_json::{Value, json};
use std::num::NonZeroU16;
use trail_base::TrailResult;
use trail_instance::invalid_reply;
use trail_tools::AppMetro;

fn endpoint(hello: &Value) -> Option<(NonZeroU16, &str)> {
    let port = NonZeroU16::new(hello["metro_port"].as_u64()?.try_into().ok()?)?;
    let id = hello["metro_app_id"].as_str()?;
    let commands = hello["commands"].as_array()?;
    (hello["offline"] == true
        && hello["can_drive"] == true
        && hello["loopback_proxy"] != true
        && hello["loopback_port"] == port.get()
        && hello["fidelity"]["metro"] == "react_native_dev_server"
        && ["metro", "metro_reload"].iter().all(|name| commands.iter().any(|v| v.as_str() == Some(*name)))
        && !id.is_empty()
        && id.len() <= 255
        && id.bytes().all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'.')))
    .then_some((port, id))
}

pub(crate) fn check(hello: &Value, requested: bool) -> TrailResult<()> {
    if requested && endpoint(hello).is_none()
        || !requested && (!hello["metro_port"].is_null() || !hello["metro_app_id"].is_null())
    {
        return Err(invalid_reply("instance_metro_policy"));
    }
    Ok(())
}

pub(crate) fn enabled(hello: &Value) -> bool {
    endpoint(hello).is_some()
}

fn binding(hello: &Value, status: &Value) -> TrailResult<AppMetro> {
    let invalid = || invalid_reply("instance_metro_status");
    let (port, app) = endpoint(hello).ok_or_else(invalid)?;
    let revision = status["revision"].as_u64().ok_or_else(invalid)?;
    let state = status["state"].as_str().ok_or_else(invalid)?;
    let can_reload = status["can_reload"].as_bool().ok_or_else(invalid)?;
    let id = status
        .get("inspector_device_id")
        .map(|value| value.as_str().filter(|id| hex(id, 32)).map(str::to_owned).ok_or_else(invalid))
        .transpose()?;
    if state != "development" && (id.is_some() || can_reload) {
        return Err(invalid());
    }
    match state {
        "unavailable" | "pending" if revision == 0 => {}
        "bundled" | "other" | "development" if revision > 0 => {}
        "failed" | "reloading" => {}
        _ => return Err(invalid()),
    }
    Ok(AppMetro { port, runtime_app_id: app.to_owned(), revision, inspector_device_id: id })
}

pub(super) async fn read(inner: &Inner) -> TrailResult<AppMetro> {
    let status = inner.exchange("metro", "", json!({})).await?;
    binding(&inner.hello, &status.value)
}

#[cfg(test)]
mod instance_tests {
    use super::*;

    #[test]
    fn metro_needs_a_driver_and_a_confirmed_load_on_the_one_approved_port() {
        let hello = json!({"can_drive":true,"offline":true,"loopback_port":4001,"metro_port":4001,
            "metro_app_id":"org.example.runtime","commands":["metro","metro_reload"],
            "fidelity":{"metro":"react_native_dev_server"}});
        check(&hello, true).unwrap();
        assert!(check(&hello, false).is_err());
        for field in ["offline", "can_drive", "loopback_port", "metro_app_id", "commands", "fidelity"] {
            let mut missing = hello.clone();
            missing[field] = Value::Null;
            assert!(check(&missing, true).is_err());
        }
        let mut other = hello.clone();
        other["loopback_port"] = 4002.into();
        assert!(check(&other, true).is_err());
        let mut status = json!({"state":"development","revision":2,"can_reload":true,
            "inspector_device_id":"0123456789abcdef0123456789abcdef"});
        let identity = binding(&hello, &status).unwrap();
        assert_eq!(identity.port.get(), 4001);
        assert_eq!(identity.runtime_app_id, "org.example.runtime");
        status["state"] = "bundled".into();
        status["can_reload"] = false.into();
        assert!(binding(&hello, &status).is_err());
        status.as_object_mut().unwrap().remove("inspector_device_id");
        assert!(binding(&hello, &status).unwrap().inspector_device_id.is_none());
        status["revision"] = 0.into();
        assert!(binding(&hello, &status).is_err());
        status["state"] = "pending".into();
        assert!(binding(&hello, &status).unwrap().inspector_device_id.is_none());
    }
}
