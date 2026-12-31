//! The list for one authenticated Mobile connection, after any provider merge. The hub's
//! catalog and its keys are shared by all clients, including this computer.

use std::net::IpAddr;
use std::sync::OnceLock;
use std::time::Duration;

use futures_util::future::join_all;
use trail_api::{DeviceDescriptor, DeviceEnvironment, DeviceListResponse, DevicePlatform};
use trail_base::{DeviceId, DeviceNamespace};
use trail_logging::{Area, Logger};
use trail_remote::{DaemonRemoteRequestCaller, RemoteClientRecord, TrailRemotePairingSAS};

use crate::transport::{MobileDeviceEvidence, MobileDeviceLookup};

static LOG: Logger = Logger::new(Area::Daemon, "mobile-devices");

pub(crate) struct MobileDeviceList {
    address: Option<IpAddr>,
    key_hash: [u8; 32],
    lookup: Option<MobileDeviceLookup>,
    /// One connection stays on the same phone, including across a cable detach or handoff.
    own: OnceLock<String>,
}

impl MobileDeviceList {
    pub(crate) fn new(caller: &DaemonRemoteRequestCaller, lookup: Option<MobileDeviceLookup>) -> Option<Self> {
        let client = caller.client.as_ref()?;
        let key_hash = TrailRemotePairingSAS::bytes(&client.key_fingerprint)?.try_into().ok()?;
        let address = ip_address(caller.source_address.as_deref());
        Some(Self { address, key_hash, lookup, own: OnceLock::new() })
    }

    pub(crate) async fn filter(&self, list: &mut DeviceListResponse) {
        if self.own.get().is_none() {
            let matches = join_all(list.devices.iter().map(|device| self.matching_id(device))).await;
            let mut matches = matches.into_iter().flatten();
            if let (Some(id), None) = (matches.next(), matches.next()) {
                self.own.get_or_init(|| id);
            }
        }
        if let Some(own) = self.own.get() {
            list.devices.retain(|device| &device.device_id != own);
        }
    }

    async fn matching_id(&self, device: &DeviceDescriptor) -> Option<String> {
        if device.platform != DevicePlatform::Ios || device.environment != DeviceEnvironment::Physical {
            return None;
        }
        let connection = device.physical_connection.as_ref()?;
        let Ok(id) = DeviceId::parse(&device.device_id) else {
            LOG.debug("Invalid catalog device ID", &[]);
            return None;
        };
        if id.namespace() != DeviceNamespace::IosDevice {
            return None;
        }
        let address = ip_address(connection.network_address.as_deref());
        let matches = if let Some(ip) = address {
            Some(ip) == self.address
        } else {
            let lookup = self.lookup.as_ref()?;
            // A missing app or an unresolved advertisement must not stall the catalog.
            let evidence = tokio::time::timeout(Duration::from_secs(1), lookup(id.native_identifier().to_owned()))
                .await
                .unwrap_or_else(|_| {
                    LOG.debug("Mobile device lookup timed out", &[]);
                    None
                })?;
            match evidence {
                MobileDeviceEvidence::Usb(bytes) => {
                    let nonce = bytes.first_chunk::<32>()?;
                    RemoteClientRecord::usb_identity(&self.key_hash, nonce) == bytes
                }
                MobileDeviceEvidence::Bonjour(address) => ip_address(Some(&address))? == self.address?,
            }
        };
        matches.then(|| device.device_id.clone())
    }
}

fn ip_address(address: Option<&str>) -> Option<IpAddr> {
    match address?.parse::<IpAddr>() {
        Ok(ip) => Some(ip.to_canonical()),
        Err(_) => {
            LOG.debug("Invalid network address for Mobile device lookup", &[]);
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use trail_api::ProtocolVersion;
    use trail_device::{
        DeviceDescriptorInit, DeviceDiscoverySnapshot, DeviceObservedState, DeviceTransport, PhysicalDeviceConnection,
    };

    use super::*;

    fn phones() -> DeviceListResponse {
        let phones = ["a", "b"].map(|id| {
            let id = DeviceId::new(DeviceNamespace::IosDevice, id).unwrap();
            let mut init = DeviceDescriptorInit::new(id, "iPhone", "iOS 27", DeviceObservedState::Started, 1);
            init.boot_identity = Some("boot".to_owned());
            init.physical_connection = Some(
                PhysicalDeviceConnection::new(
                    [DeviceTransport::Network],
                    DeviceTransport::Network,
                    "iPhone18,1",
                    None,
                    None,
                )
                .unwrap(),
            );
            trail_device::DeviceDescriptor::new(init).unwrap()
        });
        trail_wire::device_list(
            &DeviceDiscoverySnapshot::new(phones.into(), vec![]),
            &trail_wire::DeviceListContext::default(),
            "test",
            ProtocolVersion::CURRENT,
        )
        .unwrap()
    }

    #[tokio::test]
    async fn missing_or_ambiguous_evidence_keeps_both_phones_visible() {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/117
        let view = MobileDeviceList {
            address: Some("192.0.2.1".parse().unwrap()),
            key_hash: [0; 32],
            lookup: Some(Arc::new(|_| Box::pin(async { Some(MobileDeviceEvidence::Bonjour("192.0.2.1".into())) }))),
            own: OnceLock::new(),
        };
        let mut list = phones();
        let original = list.clone();
        view.filter(&mut list).await;
        assert_eq!(list, original);
        let unknown = MobileDeviceList { lookup: None, ..view };
        unknown.filter(&mut list).await;
        assert_eq!(list, original);
    }

    #[tokio::test]
    async fn a_phone_first_identified_on_an_update_stays_hidden_after_detach_only_for_that_client() {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/117
        let view = |ip: &str| MobileDeviceList {
            address: Some(ip.parse().unwrap()),
            key_hash: [0; 32],
            lookup: None,
            own: OnceLock::new(),
        };
        let client = view("192.0.2.1");
        let mut catalog = phones();
        let mut first = catalog.clone();
        client.filter(&mut first).await;
        assert_eq!(first, catalog);
        catalog.devices[0].physical_connection.as_mut().unwrap().network_address = Some("192.0.2.1".into());
        catalog.devices[1].physical_connection.as_mut().unwrap().network_address = Some("192.0.2.2".into());
        let mut update = catalog.clone();
        client.filter(&mut update).await;
        assert_eq!(update.devices, catalog.devices[1..]);
        let mut other = catalog.clone();
        view("192.0.2.2").filter(&mut other).await;
        assert_eq!(other.devices, catalog.devices[..1]);
        catalog.devices[0].physical_connection = None;
        client.filter(&mut catalog).await;
        assert_eq!(catalog, update);
    }
}
