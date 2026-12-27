//! What the lookup reads from the phone, and what it keeps.

use std::collections::HashSet;
use std::sync::Arc;

use trail_ios_device_contracts::{IosDeviceForegroundProcess, IosDeviceInstalledApp};

use crate::testing::FakeDeviceServices;
use crate::{IosDeviceApplicationProcessLookup, IosDeviceForeignAccessibilitySurface};

#[tokio::test]
async fn reinstalling_an_app_replaces_its_bundle_path_and_process() {
    let services = Arc::new(FakeDeviceServices::default());
    let app = "com.example.app";
    let install = |bundle: &str, pid| {
        let mut script = services.script.lock().unwrap();
        script.installed = vec![IosDeviceInstalledApp::new(app, "Example App", bundle)];
        script.foreground = vec![IosDeviceForegroundProcess {
            real_app_name: format!("{bundle}/Example"),
            ..IosDeviceForegroundProcess::new(pid)
        }];
    };
    let lookup = IosDeviceApplicationProcessLookup::new(
        services.clone(),
        Arc::new(|path, bundle| path.is_some_and(|path| path.starts_with(bundle))),
    );
    install("/first/Example.app", 11);
    assert_eq!(lookup.process_id(app).await.unwrap(), Some(11));
    install("/second/Example.app", 12);
    lookup.installations_changed();
    assert_eq!(lookup.process_id(app).await.unwrap(), Some(12));
}

#[tokio::test]
async fn the_home_screen_is_found_by_its_executable_and_an_app_that_is_not_installed_is_not() {
    let services = Arc::new(FakeDeviceServices::default());
    services.script.lock().unwrap().foreground = vec![
        IosDeviceForegroundProcess { is_application: false, ..IosDeviceForegroundProcess::new(12) },
        IosDeviceForegroundProcess {
            real_app_name: "/System/Library/CoreServices/SpringBoard.app/SpringBoard".to_owned(),
            is_application: false,
            ..IosDeviceForegroundProcess::new(34)
        },
    ];
    let lookup = IosDeviceApplicationProcessLookup::new(services, Arc::new(|_, _| true));

    assert_eq!(lookup.process_id(IosDeviceApplicationProcessLookup::SPRING_BOARD).await.unwrap(), Some(34));
    assert_eq!(lookup.process_id("com.example.app").await.unwrap(), None);
}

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
    assert_eq!((lookup.web_content(), *services.calls.lock().unwrap()), (HashSet::from([99]), 3));
}

#[tokio::test]
async fn a_web_page_that_started_during_the_reading_is_found_in_the_next_one() {
    let services = Arc::new(FakeDeviceServices::default());
    services.script.lock().unwrap().next_foreground = Some(vec![IosDeviceForegroundProcess {
        name: "com.apple.WebKit.WebContent".to_owned(),
        ..IosDeviceForegroundProcess::new(99)
    }]);
    let lookup = IosDeviceApplicationProcessLookup::new(services, Arc::new(|_, _| false));

    let surface = lookup.foreign_surface(99).await.unwrap();

    assert_eq!(surface, Some(IosDeviceForeignAccessibilitySurface::WebContent));
    assert_eq!(lookup.web_content(), HashSet::from([99]));
}
