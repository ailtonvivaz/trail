//! The IPv4 addresses of this machine's network interfaces, with the flags that say whether each
//! interface is up and whether it is the loopback one.

use std::io;
use std::net::Ipv4Addr;

/// One IPv4 address of an interface, with its netmask.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct InterfaceIpv4Address {
    /// The interface's name, such as `en0`.
    pub interface: String,
    pub address: Ipv4Addr,
    pub netmask: Ipv4Addr,
    /// The interface is up (`IFF_UP`).
    pub up: bool,
    /// The interface is the loopback one (`IFF_LOOPBACK`).
    pub loopback: bool,
    /// Whether the interface is Wi-Fi or Ethernet, where the system says so; `None` where only its
    /// name tells.
    pub local_network: Option<bool>,
}

/// Every IPv4 address of every interface, in the order the system lists them. An address without
/// a netmask is left out.
#[cfg(unix)]
pub fn interface_ipv4_addresses() -> io::Result<Vec<InterfaceIpv4Address>> {
    use nix::net::if_::InterfaceFlags;

    let entries = nix::ifaddrs::getifaddrs().map_err(io::Error::from)?;
    Ok(entries
        .filter_map(|entry| {
            let address = entry.address.as_ref()?.as_sockaddr_in()?.ip();
            let netmask = entry.netmask.as_ref()?.as_sockaddr_in()?.ip();
            Some(InterfaceIpv4Address {
                interface: entry.interface_name,
                address,
                netmask,
                up: entry.flags.contains(InterfaceFlags::IFF_UP),
                loopback: entry.flags.contains(InterfaceFlags::IFF_LOOPBACK),
                local_network: None,
            })
        })
        .collect())
}

/// Every IPv4 address of every interface, in the order the system lists them. The interface's name
/// is the one the person sees, such as `Ethernet`.
#[cfg(windows)]
pub fn interface_ipv4_addresses() -> io::Result<Vec<InterfaceIpv4Address>> {
    let addresses = trail_windows::interface_addresses()?;
    Ok(addresses
        .into_iter()
        .map(|entry| InterfaceIpv4Address {
            interface: entry.interface,
            address: entry.address,
            netmask: netmask(entry.prefix_length),
            up: entry.up,
            loopback: entry.loopback,
            local_network: Some(entry.local_network),
        })
        .collect())
}

/// The netmask whose first `prefix_length` bits are set.
#[cfg(windows)]
fn netmask(prefix_length: u8) -> Ipv4Addr {
    Ipv4Addr::from(u32::MAX.checked_shl(32 - u32::from(prefix_length.min(32))).unwrap_or(0))
}

/// The index of the interface named `name`; `0` (any interface) when there is none.
#[cfg(unix)]
pub fn interface_index(name: &str) -> u32 {
    nix::net::if_::if_nametoindex(name).unwrap_or(0)
}

/// The index of the interface named `name`; `0` (any interface) when there is none.
#[cfg(windows)]
pub fn interface_index(name: &str) -> u32 {
    let addresses = trail_windows::interface_addresses().unwrap_or_default();
    addresses.into_iter().find(|entry| entry.interface == name).map_or(0, |entry| entry.index)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(windows)]
    #[test]
    fn a_prefix_becomes_its_netmask() {
        let masks = [0, 8, 24, 32].map(|prefix| netmask(prefix).to_string());
        assert_eq!(masks, ["0.0.0.0", "255.0.0.0", "255.255.255.0", "255.255.255.255"]);
    }

    #[test]
    fn every_listed_address_has_its_interface_name() {
        let addresses = interface_ipv4_addresses().unwrap();
        assert!(addresses.iter().all(|entry| !entry.interface.is_empty()));
        // The loopback interface carries 127.0.0.1 on every host the daemon runs on.
        assert!(addresses.iter().any(|entry| entry.loopback && entry.address == Ipv4Addr::LOCALHOST));
    }

    #[test]
    fn an_unknown_interface_has_index_zero() {
        assert_eq!(interface_index("no-such-interface"), 0);
    }
}
