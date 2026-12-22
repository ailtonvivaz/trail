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
            })
        })
        .collect())
}

/// Every IPv4 address of every interface: none on a host whose interfaces this crate does not
/// read yet.
#[cfg(not(unix))]
pub fn interface_ipv4_addresses() -> io::Result<Vec<InterfaceIpv4Address>> {
    Ok(Vec::new())
}

/// The index of the interface named `name`; `0` (any interface) when there is none.
#[cfg(unix)]
pub fn interface_index(name: &str) -> u32 {
    nix::net::if_::if_nametoindex(name).unwrap_or(0)
}

/// The index of the interface named `name`; `0` (any interface) on a host whose interfaces this
/// crate does not read yet.
#[cfg(not(unix))]
pub fn interface_index(_name: &str) -> u32 {
    0
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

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
