use std::collections::HashMap;
use std::sync::{LazyLock, Mutex, PoisonError};

#[cfg(target_os = "macos")]
use crate::native;
#[cfg(not(target_os = "macos"))]
use crate::portable as native;

static RESOLVED: LazyLock<Mutex<HashMap<String, Option<String>>>> = LazyLock::new(Mutex::default);

/// The commercial name of an Apple device model from its `ProductType` (`iPhone16,1` →
/// "iPhone 15 Pro", `iPad16,3` → "iPad Pro 11-inch (M4)"), as the Mac's own device-model types
/// describe it (the `com.apple.device-model-code` tag class Finder uses for connected devices).
/// `None` when this Mac does not know the model, such as a device newer than its macOS: the client
/// then shows the `ProductType` itself. Each `ProductType` is looked up once per process: discovery
/// maps the device on every tick.
pub struct IosDeviceModelName;

impl IosDeviceModelName {
    pub fn name(product_type: Option<&str>) -> Option<String> {
        let product_type = product_type.filter(|product_type| !product_type.is_empty())?;
        let resolved = || RESOLVED.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(cached) = resolved().get(product_type) {
            return cached.clone();
        }
        let name = Self::look_up(product_type);
        resolved().insert(product_type.to_owned(), name.clone());
        name
    }

    pub fn look_up(product_type: &str) -> Option<String> {
        native::device_model_description(product_type)
    }
}
