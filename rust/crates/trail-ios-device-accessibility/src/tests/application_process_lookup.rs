//! What the lookup reads from the phone, and what it keeps.

use std::collections::HashSet;
use std::sync::Arc;

use trail_ios_device_contracts::IosDeviceForegroundProcess;

use crate::testing::FakeDeviceServices;
use crate::{IosDeviceApplicationProcessLookup, IosDeviceForeignAccessibilitySurface};

#[tokio::test]
async fn what_a_process_draws_is_read_once() {
    let services = Arc::new(FakeDeviceServices::default());
    services.script.lock().unwrap().foreground = vec![
        IosDeviceForegroundProcess {
            real_app_name: "/System/Library/CoreServices/SpringBoard.app/SpringBoard".to_owned(),
            ..IosDeviceForegroundProcess::new(34)
        },
        IosDeviceForegroundProcess {
            name: "com.apple.WebKit.WebContent".to_owned(),
            ..IosDeviceForegroundProcess::new(99)
        },
        IosDeviceForegroundProcess::new(120),
    ];
    let lookup = IosDeviceApplicationProcessLookup::new(services.clone(), Arc::new(|_, _| false));
    assert_eq!(lookup.web_content(), HashSet::new());

    let springboard = Some(IosDeviceForeignAccessibilitySurface::SpringBoard);
    let web_content = Some(IosDeviceForeignAccessibilitySurface::WebContent);
    for (pid, surface) in [(34, springboard), (99, web_content), (120, None)] {
        assert_eq!(lookup.foreign_surface(pid).await.unwrap(), surface);
    }
    assert_eq!((lookup.web_content(), *services.calls.lock().unwrap()), (HashSet::from([99]), 1));

    // One that the phone does not list is not looked for again either.
    for _ in 0..2 {
        assert_eq!(lookup.foreign_surface(7).await.unwrap(), None);
    }
    assert_eq!((lookup.web_content(), *services.calls.lock().unwrap()), (HashSet::from([99]), 2));
}
