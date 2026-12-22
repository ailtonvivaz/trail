//! The capability table of the state tools.

use std::collections::HashSet;

use trail_device::PhysicalDeviceDiagnostic;
use trail_ios_device_contracts::IosDeviceServiceName;
use trail_tools::{ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus};

use super::all_services;
use crate::IosDeviceStateCapabilities;

fn capability(id: ToolCapabilityId, report: &[ToolCapabilityAvailability]) -> &ToolCapabilityAvailability {
    report.iter().find(|entry| entry.id == id).unwrap()
}

#[test]
fn with_every_service_offered_location_performance_clipboard_and_settings_are_ready() {
    let report = IosDeviceStateCapabilities::report(&all_services(), true);
    for id in [
        ToolCapabilityId::Location,
        ToolCapabilityId::Performance,
        ToolCapabilityId::Clipboard,
        ToolCapabilityId::Accessibility,
    ] {
        let entry = capability(id, &report);
        assert_eq!(entry.status, ToolCapabilityStatus::Ready);
        assert!(entry.operations.iter().all(|operation| operation.status == ToolCapabilityStatus::Ready));
    }
    let location: Vec<&str> = capability(ToolCapabilityId::Location, &report)
        .operations
        .iter()
        .map(|operation| operation.id.as_str())
        .collect();
    assert_eq!(location, ["clear", "current", "set"]);
}

#[test]
fn without_the_instruments_hub_location_and_performance_say_ddi_missing() {
    let services = [IosDeviceServiceName::PASTEBOARD, IosDeviceServiceName::CONFIGURATION].map(str::to_owned);
    let report = IosDeviceStateCapabilities::report(&services, true);
    for id in [ToolCapabilityId::Location, ToolCapabilityId::Performance] {
        let entry = capability(id, &report);
        assert_eq!(entry.status, ToolCapabilityStatus::Unavailable);
        assert_eq!(
            entry.diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str()),
            Some(PhysicalDeviceDiagnostic::DeveloperDiskImageMissing.as_str())
        );
        assert!(entry.operations.iter().all(|operation| operation.diagnostic.is_some()));
    }
    assert_eq!(capability(ToolCapabilityId::Clipboard, &report).status, ToolCapabilityStatus::Ready);
}

#[test]
fn without_the_pasteboard_or_configuration_service_the_os_version_is_unsupported() {
    let report = IosDeviceStateCapabilities::report(&[IosDeviceServiceName::INSTRUMENTS.to_owned()], true);
    for id in [ToolCapabilityId::Clipboard, ToolCapabilityId::Accessibility] {
        assert_eq!(
            capability(id, &report).diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str()),
            Some(PhysicalDeviceDiagnostic::OsVersionUnsupported.as_str())
        );
    }
}

#[test]
fn what_a_physical_device_lacks_says_why_and_regional_is_ready_over_lockdown() {
    let report = IosDeviceStateCapabilities::report(&[], true);
    for id in [ToolCapabilityId::Permissions, ToolCapabilityId::Biometrics, ToolCapabilityId::Camera] {
        let entry = capability(id, &report);
        assert_eq!(entry.status, ToolCapabilityStatus::Unavailable);
        assert_eq!(
            entry.diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str()),
            Some(PhysicalDeviceDiagnostic::PhysicalUnsupported.as_str())
        );
        assert!(entry.operations.iter().all(|operation| {
            operation.status == ToolCapabilityStatus::Unavailable && operation.diagnostic.is_some()
        }));
    }
    let regional = capability(ToolCapabilityId::Regional, &report);
    assert_eq!(regional.status, ToolCapabilityStatus::Ready);
    let operations: Vec<&str> = regional.operations.iter().map(|operation| operation.id.as_str()).collect();
    assert_eq!(operations, ["get", "set"]);
    assert!(regional.operations.iter().all(|operation| operation.status == ToolCapabilityStatus::Ready));
}

#[test]
fn the_table_has_no_duplicates_and_non_ready_operations_explain_themselves() {
    for services in [Vec::new(), all_services()] {
        let report = IosDeviceStateCapabilities::report(&services, true);
        let ids: HashSet<ToolCapabilityId> = report.iter().map(|entry| entry.id).collect();
        assert_eq!(ids.len(), report.len());
        for entry in &report {
            assert!(!entry.operations.is_empty());
            let operations: HashSet<&str> = entry.operations.iter().map(|operation| operation.id.as_str()).collect();
            assert_eq!(operations.len(), entry.operations.len());
            assert!(entry.operations.iter().all(|operation| {
                operation.status == ToolCapabilityStatus::Ready || operation.diagnostic.is_some()
            }));
        }
    }
}
