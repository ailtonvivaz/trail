use crate::IosSimulatorClipboardRoute;
use crate::clipboard::clipboard_route;
use crate::tests::support::guest_services;

#[test]
fn devicectl_only_where_the_guest_has_dtpasteboardd() {
    assert_eq!(clipboard_route(&guest_services(true, "1174.20")), IosSimulatorClipboardRoute::Devicectl);
}

#[test]
fn without_the_guest_service_the_simctl_route_carries_it() {
    assert_eq!(clipboard_route(&guest_services(false, "1051.17.7")), IosSimulatorClipboardRoute::Simctl);
}

#[test]
fn a_guest_service_under_a_core_simulator_that_predates_it_is_not_trusted() {
    assert_eq!(clipboard_route(&guest_services(true, "1051.17.7")), IosSimulatorClipboardRoute::Simctl);
}
