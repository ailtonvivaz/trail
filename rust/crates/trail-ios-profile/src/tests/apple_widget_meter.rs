use std::sync::Arc;

use crate::poster_gallery_reaper::ExtensionIdentity;
use crate::{AppleWidgetMeter, LaunchdSimGuestProcess, PosterGalleryReaper};

#[test]
fn only_apples_widget_extensions_count() {
    let paths = ["/maps", "/news", "/exampleapp", "/poster", "/SpringBoard"];
    let meter = AppleWidgetMeter::new(
        Arc::new(move |_| {
            Some(
                paths
                    .iter()
                    .zip(1..)
                    .map(|(path, pid)| LaunchdSimGuestProcess { pid, executable_path: (*path).to_owned() })
                    .collect(),
            )
        }),
        Arc::new(|pid| u64::from(pid.unsigned_abs()) * 100),
        Arc::new(|path| {
            let (point, bundle_id) = match path {
                "/maps" => (AppleWidgetMeter::EXTENSION_POINT, "com.apple.Maps.GeneralMapsWidget"),
                "/news" => (AppleWidgetMeter::EXTENSION_POINT, "com.apple.news.widget"),
                "/exampleapp" => (AppleWidgetMeter::EXTENSION_POINT, "com.example.app.widget"),
                "/poster" => (PosterGalleryReaper::EXTENSION_POINT, "com.apple.PridePoster"),
                _ => return None,
            };
            Some(ExtensionIdentity { point: point.to_owned(), bundle_id: bundle_id.to_owned() })
        }),
    );

    assert_eq!(meter.apple_widgets_footprint("SIM"), Some(300));
}

#[test]
fn a_device_that_is_down_is_not_zero() {
    let meter = AppleWidgetMeter::new(Arc::new(|_| None), Arc::new(|_| 0), Arc::new(|_| None));

    assert_eq!(meter.apple_widgets_footprint("SIM"), None);
}
