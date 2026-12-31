use std::collections::{BTreeMap, BTreeSet, HashMap};

use trail_device::DeviceTransport;

use crate::usbmuxd_client::{UsbMuxdDevice, UsbMuxdEvent};

/// A physical device the host can reach right now, USB and Wi-Fi merged under one UDID.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosPresentDevice {
    pub udid: String,
    /// Distinct transports in canonical order (USB first).
    pub transports: Vec<DeviceTransport>,
    /// Changes every time the device goes from absent to present, so a cache of what lockdown said
    /// is dropped when the phone is replugged or rebooted. A second transport does not change it.
    pub attach_generation: u64,
    /// The device's IP address on the network, from the direct discovery (never usbmuxd's); `None`
    /// when it is not there.
    pub network_address: Option<String>,
}

impl IosPresentDevice {
    pub fn new(
        udid: impl Into<String>,
        mut transports: Vec<DeviceTransport>,
        attach_generation: u64,
        network_address: Option<String>,
    ) -> Self {
        transports.sort();
        Self { udid: udid.into(), transports, attach_generation, network_address }
    }

    pub fn active_transport(&self) -> DeviceTransport {
        if self.transports.contains(&DeviceTransport::Usb) { DeviceTransport::Usb } else { DeviceTransport::Network }
    }
}

/// In-memory picture of the devices the host reaches: USB from usbmuxd's attached devices, the
/// network from the direct discovery (heartbeat presence). usbmuxd's own Network entries are
/// ignored: one path to a phone on Wi-Fi. Detach events carry only the mux id, so the registry keeps
/// every USB entry by mux id and derives the per-UDID view.
#[derive(Debug, Clone, Default)]
pub struct IosDeviceRegistry {
    entries: BTreeMap<i64, UsbMuxdDevice>,
    generations: HashMap<String, u64>,
    last_generation: u64,
    /// Phones whose heartbeat is alive, by UDID, with the IP they answer on.
    network: HashMap<String, String>,
    /// USB devices in a brief expected re-enumeration grace (e.g. iOS 26 CMIO USB Config 4↔5):
    /// keeps USB present until either the cable re-attaches or the grace expires.
    usb_reenumerating: BTreeSet<String>,
}

impl IosDeviceRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    /// A phone the direct discovery found alive (`address`) or lost (`None`). Every appearance after
    /// a loss is a new attach (a new generation, as a replug), unless the cable keeps the phone
    /// attached throughout.
    pub fn set_network(&mut self, udid: &str, address: Option<String>) {
        let Some(address) = address else {
            if self.network.remove(udid).is_some() && !self.has_usb(udid) {
                self.generations.remove(udid);
            }
            return;
        };
        if !self.network.contains_key(udid) && !self.has_usb(udid) {
            self.new_generation(udid);
        }
        self.network.insert(udid.to_owned(), address);
    }

    /// Replaces the USB entries with a fresh `ListDevices` snapshot (its Network entries are
    /// ignored).
    pub fn replace_all(&mut self, devices: &[UsbMuxdDevice]) {
        self.entries = devices
            .iter()
            .filter(|device| device.transport == DeviceTransport::Usb)
            .map(|device| (device.mux_id, device.clone()))
            .collect();
        for device in self.entries.values() {
            self.usb_reenumerating.remove(&device.udid);
        }
        let present: BTreeSet<String> = self
            .entries
            .values()
            .map(|device| device.udid.clone())
            .chain(self.usb_reenumerating.iter().cloned())
            .chain(self.network.keys().cloned())
            .collect();
        self.generations.retain(|udid, _| present.contains(udid));
        for udid in &present {
            if !self.generations.contains_key(udid) {
                self.new_generation(udid);
            }
        }
    }

    pub(crate) fn usb_mux_id(&self, udid: &str) -> Option<i64> {
        self.entries.values().find(|entry| entry.udid == udid).map(|entry| entry.mux_id)
    }

    /// The UDID of the tracked USB entry with `mux_id`, if any.
    pub fn usb_udid(&self, mux_id: i64) -> Option<&str> {
        self.entries.get(&mux_id).map(|device| device.udid.as_str())
    }

    /// Holds USB presence for `udid` across an expected brief re-enumeration.
    pub fn begin_usb_reenumeration(&mut self, udid: &str) {
        self.usb_reenumerating.insert(udid.to_owned());
        if !self.generations.contains_key(udid) {
            self.new_generation(udid);
        }
    }

    /// Ends the re-enumeration grace for `udid` (it expired without a re-attach).
    pub fn end_usb_reenumeration(&mut self, udid: &str) {
        if self.usb_reenumerating.remove(udid) && !self.has_usb(udid) && !self.network.contains_key(udid) {
            self.generations.remove(udid);
        }
    }

    /// Applies one attach, detach or pairing event.
    pub fn apply(&mut self, event: &UsbMuxdEvent) {
        match event {
            UsbMuxdEvent::Attached(device) => {
                if device.transport != DeviceTransport::Usb {
                    return;
                }
                self.usb_reenumerating.remove(&device.udid);
                if !self.generations.contains_key(&device.udid) {
                    self.new_generation(&device.udid);
                }
                self.entries.insert(device.mux_id, device.clone());
            }
            UsbMuxdEvent::Detached { mux_id } => {
                let Some(removed) = self.entries.remove(mux_id) else { return };
                if !self.has_usb(&removed.udid) && !self.network.contains_key(&removed.udid) {
                    self.generations.remove(&removed.udid);
                }
            }
            UsbMuxdEvent::Paired { mux_id } => {
                // The user tapped Trust: what lockdown answered for this plug (untrusted) is over. A
                // new generation makes every reader ask again, as a replug would, with no cable
                // moved.
                let Some(udid) = self.usb_udid(*mux_id).map(str::to_owned) else { return };
                self.new_generation(&udid);
            }
        }
    }

    /// usbmuxd is gone: its entries go; the network ones stay (they do not depend on it).
    pub fn clear(&mut self) {
        self.entries.clear();
        self.usb_reenumerating.clear();
        self.generations.retain(|udid, _| self.network.contains_key(udid));
    }

    pub fn devices(&self) -> Vec<IosPresentDevice> {
        let usb: BTreeSet<&str> = self
            .entries
            .values()
            .map(|device| device.udid.as_str())
            .chain(self.usb_reenumerating.iter().map(String::as_str))
            .collect();
        let all: BTreeSet<&str> = usb.iter().copied().chain(self.network.keys().map(String::as_str)).collect();
        all.into_iter()
            .map(|udid| {
                let mut transports = Vec::new();
                if usb.contains(udid) {
                    transports.push(DeviceTransport::Usb);
                }
                if self.network.contains_key(udid) {
                    transports.push(DeviceTransport::Network);
                }
                IosPresentDevice::new(
                    udid,
                    transports,
                    self.generations.get(udid).copied().unwrap_or(0),
                    self.network.get(udid).cloned(),
                )
            })
            .collect()
    }

    fn new_generation(&mut self, udid: &str) {
        self.last_generation += 1;
        self.generations.insert(udid.to_owned(), self.last_generation);
    }

    fn has_usb(&self, udid: &str) -> bool {
        self.usb_reenumerating.contains(udid) || self.entries.values().any(|device| device.udid == udid)
    }
}
