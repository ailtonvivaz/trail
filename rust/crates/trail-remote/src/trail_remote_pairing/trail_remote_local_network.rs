//! Which IPv4 addresses count as "the local network" for Trail Mobile, shared by the Mac's
//! listener and the device's pairing link so both sides draw the same line.
//!
//! A private address (RFC 1918) is local wherever it is. Some networks hand out addresses from a
//! public range inside the building (a coworking Wi-Fi on `20.0.6.0/24`, say). Those count only
//! on-link: the other end must be in the subnet of one of this machine's Wi-Fi or Ethernet
//! interfaces. Someone elsewhere on the internet is never on-link, and cannot pose as one either:
//! a TCP handshake needs the replies, and those go to the real address inside the network.

use std::collections::BTreeSet;
use std::fmt;

use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "remote-access");

/// The local network's rules.
#[derive(Debug, Clone, Copy)]
pub struct TrailRemoteLocalNetwork;

/// An IPv4 subnet: `address/prefix_length`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct Subnet {
    pub network: u32,
    pub prefix_length: u32,
}

impl Subnet {
    /// The subnet of `address` under `netmask`; `None` when either is not a dotted IPv4 address or
    /// the netmask is not ones then zeros.
    pub fn new(address: &str, netmask: &str) -> Option<Self> {
        let address = TrailRemoteLocalNetwork::ipv4(address)?;
        let mask = TrailRemoteLocalNetwork::ipv4(netmask)?;
        let length = mask.count_ones();
        if length == 0 || mask != u32::MAX << (32 - length) {
            return None;
        }
        Some(Self { network: address & mask, prefix_length: length })
    }

    pub fn contains(&self, address: &str) -> bool {
        let Some(value) = TrailRemoteLocalNetwork::ipv4(address) else { return false };
        value & (u32::MAX << (32 - self.prefix_length)) == self.network
    }
}

impl fmt::Display for Subnet {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        let [a, b, c, d] = self.network.to_be_bytes();
        write!(formatter, "{a}.{b}.{c}.{d}/{}", self.prefix_length)
    }
}

/// One IPv4 address of a Wi-Fi or Ethernet interface of this machine.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct InterfaceAddress {
    pub interface: String,
    pub address: String,
    pub subnet: Subnet,
}

impl InterfaceAddress {
    pub fn new(interface: impl Into<String>, address: impl Into<String>, subnet: Subnet) -> Self {
        Self { interface: interface.into(), address: address.into(), subnet }
    }

    /// RFC 1918: reachable from anywhere in its private network, not only on-link.
    pub fn is_private(&self) -> bool {
        TrailRemoteLocalNetwork::is_private(&self.address)
    }

    /// Whether this address counts as the local network: private, or from a public range on a
    /// subnet no wider than `MINIMUM_PUBLIC_RANGE_PREFIX`.
    pub fn is_local_network(&self) -> bool {
        self.is_private() || self.subnet.prefix_length >= TrailRemoteLocalNetwork::MINIMUM_PUBLIC_RANGE_PREFIX
    }
}

impl TrailRemoteLocalNetwork {
    /// The widest subnet an address from a public range may have and still count as the local
    /// network: `/20`, 4096 addresses. A wider one (an ISP handing out a `/8` or `/16`, a typo in a
    /// router) is too wide to trust the netmask as "this building", so it does not count.
    pub const MINIMUM_PUBLIC_RANGE_PREFIX: u32 = 20;

    /// Whether `address` is a dotted IPv4 address in a private range (RFC 1918): `10.0.0.0/8`,
    /// `172.16.0.0/12` or `192.168.0.0/16`.
    pub fn is_private(address: &str) -> bool {
        let Some(value) = Self::ipv4(address) else { return false };
        match value >> 24 {
            10 => true,
            172 => (16..=31).contains(&((value >> 16) & 0xFF)),
            192 => (value >> 16) & 0xFF == 168,
            _ => false,
        }
    }

    /// Whether `address` may serve as a Trail Mobile address on its interface: a usable unicast
    /// IPv4, not loopback, link-local (`169.254.x.x`), unspecified, multicast or broadcast.
    pub fn is_eligible(address: &str) -> bool {
        let Some(value) = Self::ipv4(address) else { return false };
        let first = value >> 24;
        if first == 0 || first == 127 || first >= 224 {
            return false;
        }
        // 169.254.0.0/16
        value >> 16 != 0xA9FE
    }

    /// Whether `interface` is Wi-Fi or Ethernet, by the names the system gives them. VPN tunnels
    /// (`utun`, `tun`, `wg`), cellular (`pdp_ip`), containers (`docker`, `br-`, `veth`, `virbr`) and
    /// the like are not.
    pub fn is_wifi_or_ethernet(interface: &str) -> bool {
        let prefixes: &[&str] = if cfg!(target_os = "linux") { &["en", "eth", "wl"] } else { &["en", "bridge"] };
        prefixes.iter().any(|prefix| interface.starts_with(prefix))
    }

    /// Up, non-loopback IPv4 addresses of this machine's Wi-Fi and Ethernet interfaces
    /// (`is_wifi_or_ethernet`) that are eligible (`is_eligible`).
    pub fn interface_addresses() -> Vec<InterfaceAddress> {
        let entries = match trail_host::interface_ipv4_addresses() {
            Ok(entries) => entries,
            Err(error) => {
                LOG.debug("Interface addresses could not be read", &[("error", LogValue::error(&error))]);
                return Vec::new();
            }
        };
        let mut found = BTreeSet::new();
        for entry in entries {
            if !entry.up || entry.loopback {
                continue;
            }
            if !entry.local_network.unwrap_or_else(|| Self::is_wifi_or_ethernet(&entry.interface)) {
                continue;
            }
            let address = entry.address.to_string();
            if !Self::is_eligible(&address) {
                continue;
            }
            let Some(subnet) = Subnet::new(&address, &entry.netmask.to_string()) else { continue };
            found.insert(InterfaceAddress { interface: entry.interface, address, subnet });
        }
        let mut addresses: Vec<InterfaceAddress> = found.into_iter().collect();
        addresses.sort_by(|left, right| left.address.cmp(&right.address));
        addresses
    }

    /// Whether `host` (a dotted IPv4) is on the local network as seen from this machine: private,
    /// or inside the subnet of one of `interfaces`.
    pub fn is_local(host: &str, interfaces: &[InterfaceAddress]) -> bool {
        if !Self::is_eligible(host) {
            return false;
        }
        if Self::is_private(host) {
            return true;
        }
        interfaces.iter().any(|entry| entry.is_local_network() && entry.subnet.contains(host))
    }

    /// The value of a dotted IPv4 address: four parts of up to three characters, each a number
    /// from 0 to 255 that may carry a sign (`+1`, `-0`).
    pub(crate) fn ipv4(text: &str) -> Option<u32> {
        let parts: Vec<&str> = text.split('.').collect();
        if parts.len() != 4 {
            return None;
        }
        let mut value: u32 = 0;
        for part in parts {
            if part.is_empty() || part.len() > 3 || !part.is_ascii() {
                return None;
            }
            value = (value << 8) | u32::from(octet(part)?);
        }
        Some(value)
    }
}

/// A part of a dotted address read as an unsigned byte: an optional sign, then digits; a negative
/// one only as zero.
fn octet(part: &str) -> Option<u8> {
    let (negative, digits) = match part.as_bytes().first()? {
        b'+' => (false, &part[1..]),
        b'-' => (true, &part[1..]),
        _ => (false, part),
    };
    if digits.is_empty() || !digits.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    let value: u32 = digits.parse().ok()?;
    if negative && value != 0 {
        return None;
    }
    u8::try_from(value).ok()
}
