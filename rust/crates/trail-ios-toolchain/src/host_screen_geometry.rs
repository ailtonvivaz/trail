use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{ScreenGeometry, ScreenPixelSize, ScreenRect};

use crate::native::{IosSimulatorPrivateFrameworks, PlatformObject, pooled, resolve_simulator_device};
use crate::toolchain_resolver::IosSimulatorToolchainResolver;

#[async_trait]
pub trait IosSimulatorHostScreenGeometryResolving: Send + Sync {
    /// Portrait main-screen geometry of the booted Simulator, read on the host.
    async fn resolve(&self) -> TrailResult<ScreenGeometry>;
    /// Integrated (built-in) panels of the Simulator's device type: 2 on a foldable.
    async fn integrated_panel_count(&self) -> TrailResult<usize>;
}

/// The biometric sensor of a Simulator device type.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IosSimulatorBiometricHardware {
    FaceId,
    TouchId,
    None,
}

/// The displays and sensors a device type declares in its `capabilities.plist`, as far as Trail
/// reads them. `None` in `displays` when the profile has no such list.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct IosSimulatorDeviceCapabilities {
    /// The `displayType` of every display port.
    pub displays: Option<Vec<Option<String>>>,
    pub has_face_id: bool,
    pub has_touch_id: bool,
}

impl IosSimulatorDeviceCapabilities {
    /// `displays` names every display port, of which only `integrated` ones are panels.
    ///
    /// `displays` arrived with Xcode 27's device type profiles, together with the multi-panel
    /// devices it exists to describe. Xcode 26's profiles have no such key and no foldable to
    /// describe. Its absence therefore means one integrated panel, not a device type Trail failed
    /// to read.
    ///
    /// The shape of the data decides this, never the Xcode version number: the Xcode driving the
    /// simulator is not always the one the person selected, so a version comparison here would be
    /// asking the wrong object.
    pub fn integrated_panel_count(&self) -> TrailResult<usize> {
        let Some(displays) = &self.displays else { return Ok(1) };
        match displays.iter().filter(|kind| kind.as_deref() == Some("integrated")).count() {
            0 => Err(unavailable("CoreSimulator reported no integrated Simulator display.")),
            count => Ok(count),
        }
    }

    pub fn biometric_hardware(&self) -> IosSimulatorBiometricHardware {
        match (self.has_face_id, self.has_touch_id) {
            (true, _) => IosSimulatorBiometricHardware::FaceId,
            (false, true) => IosSimulatorBiometricHardware::TouchId,
            (false, false) => IosSimulatorBiometricHardware::None,
        }
    }

    fn read(device_type: &PlatformObject) -> TrailResult<Self> {
        Self::from_property_list(device_type.value("capabilities").as_ref())
    }

    /// `capabilities` is the whole `capabilities.plist` of the device type.
    fn from_property_list(capabilities: Option<&PlatformObject>) -> TrailResult<Self> {
        let inner = capabilities
            .and_then(|root| root.entry("capabilities"))
            .filter(PlatformObject::is_dictionary)
            .ok_or_else(|| unavailable("CoreSimulator does not expose the Simulator device capabilities."))?;
        let flag = |key| inner.entry(key).and_then(|value| value.as_bool()).unwrap_or(false);
        Ok(Self {
            displays: inner
                .entry("displays")
                .and_then(|displays| displays.as_array())
                .map(|displays| displays.iter().map(|display| display.entry("displayType")?.as_string()).collect()),
            has_face_id: flag("pearl-id"),
            has_touch_id: flag("touch-id"),
        })
    }
}

/// Reads the main-screen pixel size and scale of the Simulator's `SimDeviceType` through the
/// in-process CoreSimulator service. This seeds the SimulatorKit stream, the device frame and the
/// presented screenshot; the framebuffer itself stays the authority for the live pixel size and
/// therefore for orientation.
#[derive(Debug, Clone)]
pub struct IosSimulatorHostScreenGeometry {
    pub udid: String,
    /// The device type's geometry is static; only live-screen callers need a booted device.
    pub require_booted: bool,
}

#[async_trait]
impl IosSimulatorHostScreenGeometryResolving for IosSimulatorHostScreenGeometry {
    async fn resolve(&self) -> TrailResult<ScreenGeometry> {
        self.with_device_type(|device_type| {
            let size = device_type.value("mainScreenSize").and_then(|value| value.as_size());
            let scale = device_type.value("mainScreenScale").and_then(|value| value.as_f64());
            let (Some((width, height)), Some(scale)) = (size, scale) else {
                return Err(unavailable("CoreSimulator does not expose the Simulator main-screen geometry."));
            };
            host_screen_geometry(width, height, scale)
        })
        .await
    }

    async fn integrated_panel_count(&self) -> TrailResult<usize> {
        self.with_device_type(|device_type| IosSimulatorDeviceCapabilities::read(device_type)?.integrated_panel_count())
            .await
    }
}

impl IosSimulatorHostScreenGeometry {
    pub fn new(udid: impl Into<String>) -> Self {
        Self { udid: udid.into(), require_booted: true }
    }

    /// For a device that may be off: its type is static.
    pub fn of_device_type(udid: impl Into<String>) -> Self {
        Self { udid: udid.into(), require_booted: false }
    }

    /// The biometric sensor the device type declares: the iPhone Duo and SE have Touch ID, the rest
    /// Face ID.
    pub async fn biometric_hardware(&self) -> TrailResult<IosSimulatorBiometricHardware> {
        self.with_device_type(|device_type| Ok(IosSimulatorDeviceCapabilities::read(device_type)?.biometric_hardware()))
            .await
    }

    async fn with_device_type<T: Send + 'static>(
        &self,
        body: impl FnOnce(&PlatformObject) -> TrailResult<T> + Send + 'static,
    ) -> TrailResult<T> {
        let Self { udid, require_booted } = self.clone();
        let read = tokio::task::spawn_blocking(move || {
            let code = TrailErrorCode::CapabilityUnavailable;
            let frameworks =
                IosSimulatorPrivateFrameworks::load_active(false, &IosSimulatorToolchainResolver::default())
                    .map_err(|error| error.trail_error(code))?;
            pooled(|| {
                let device = resolve_simulator_device(&udid, &frameworks.toolchain, require_booted, code)?;
                let device_type = device
                    .value("deviceType")
                    .ok_or_else(|| unavailable("CoreSimulator does not expose the Simulator device type."))?;
                body(&device_type)
            })
        });
        read.await.unwrap_or_else(|_| {
            Err(TrailError::new(TrailErrorCode::Internal, "Reading the Simulator device type did not finish."))
        })
    }
}

pub fn host_screen_geometry(pixel_width: f64, pixel_height: f64, scale: f64) -> TrailResult<ScreenGeometry> {
    let (width, height) = (pixel_width.round(), pixel_height.round());
    if !(width > 0.0 && height > 0.0 && scale.is_finite() && scale > 0.0) {
        return Err(unavailable("CoreSimulator reported an empty Simulator main-screen geometry."));
    }
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, width / scale, height / scale)?,
        Some(ScreenPixelSize::new(width as i64, height as i64)?),
        scale,
        None,
        None,
        None,
    )
}

fn unavailable(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
}

#[cfg(test)]
mod tests {
    use objc2::rc::Retained;
    use objc2_foundation::{NSArray, NSDictionary, NSNumber, NSObject, NSString};

    use super::*;

    fn text(value: &str) -> Retained<NSObject> {
        Retained::into_super(NSString::from_str(value))
    }

    fn flag(value: bool) -> Retained<NSObject> {
        Retained::into_super(Retained::into_super(NSNumber::new_bool(value)))
    }

    fn list(values: &[Retained<NSObject>]) -> Retained<NSObject> {
        Retained::into_super(NSArray::from_retained_slice(values))
    }

    fn dictionary(entries: &[(&str, Retained<NSObject>)]) -> Retained<NSObject> {
        let keys: Vec<_> = entries.iter().map(|(key, _)| NSString::from_str(key)).collect();
        let keys: Vec<&NSString> = keys.iter().map(|key| &**key).collect();
        let values: Vec<&NSObject> = entries.iter().map(|(_, value)| &**value).collect();
        Retained::into_super(NSDictionary::from_slices(&keys, &values))
    }

    fn read(root: Retained<NSObject>) -> TrailResult<IosSimulatorDeviceCapabilities> {
        IosSimulatorDeviceCapabilities::from_property_list(Some(&PlatformObject::new(root)))
    }

    fn with_displays(types: &[&str]) -> Retained<NSObject> {
        let displays: Vec<_> = types.iter().map(|kind| dictionary(&[("displayType", text(kind))])).collect();
        dictionary(&[("capabilities", dictionary(&[("displays", list(&displays))]))])
    }

    fn panels(root: Retained<NSObject>) -> TrailResult<usize> {
        read(root)?.integrated_panel_count()
    }

    #[test]
    fn the_integrated_panels_of_the_device_type_are_counted() {
        // Measured capabilities.plist display lists (iPhone 17 Pro, iPhone Duo).
        assert_eq!(panels(with_displays(&["integrated", "tvOut", "carPlay", "scene"])), Ok(1));
        assert_eq!(panels(with_displays(&["integrated", "integrated", "tvOut", "carPlay", "scene"])), Ok(2));
        assert!(panels(dictionary(&[("iconState", dictionary(&[]))])).is_err());
        assert!(panels(with_displays(&["tvOut"])).is_err());
    }

    #[test]
    fn a_profile_without_a_display_list_has_one_integrated_panel() {
        let inner = dictionary(&[("pearl-id", flag(true)), ("idiom", text("phone"))]);
        assert_eq!(panels(dictionary(&[("capabilities", inner)])), Ok(1));
    }

    #[test]
    fn the_sensor_of_the_device_type_decides_face_id_or_touch_id() {
        let sensor = |pearl, touch| {
            let inner = dictionary(&[("pearl-id", flag(pearl)), ("touch-id", flag(touch))]);
            read(dictionary(&[("capabilities", inner)])).map(|capabilities| capabilities.biometric_hardware())
        };
        // Measured capabilities.plist: iPhone 17 Pro, iPhone Duo, an iPad without a sensor.
        assert_eq!(sensor(true, false), Ok(IosSimulatorBiometricHardware::FaceId));
        assert_eq!(sensor(false, true), Ok(IosSimulatorBiometricHardware::TouchId));
        assert_eq!(sensor(false, false), Ok(IosSimulatorBiometricHardware::None));
        assert!(IosSimulatorDeviceCapabilities::from_property_list(None).is_err());
    }
}
