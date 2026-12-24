//! The computer's network interfaces and who listens on a port.
#![allow(unsafe_code)]

use std::io;
use std::net::Ipv4Addr;
use std::ptr::null_mut;

use windows_sys::Win32::Foundation::{ERROR_BUFFER_OVERFLOW, ERROR_INSUFFICIENT_BUFFER, ERROR_NO_DATA, NO_ERROR};
use windows_sys::Win32::NetworkManagement::IpHelper::{
    GAA_FLAG_INCLUDE_GATEWAYS, GAA_FLAG_SKIP_ANYCAST, GAA_FLAG_SKIP_DNS_SERVER, GAA_FLAG_SKIP_MULTICAST,
    GAA_FLAG_SKIP_UNICAST, GetAdaptersAddresses, GetExtendedTcpTable, IF_TYPE_ETHERNET_CSMACD, IF_TYPE_IEEE80211,
    IF_TYPE_SOFTWARE_LOOPBACK, IP_ADAPTER_ADDRESSES_LH, MIB_TCPROW_OWNER_PID, MIB_TCPTABLE_OWNER_PID,
    TCP_TABLE_OWNER_PID_LISTENER,
};
use windows_sys::Win32::NetworkManagement::Ndis::IfOperStatusUp;
use windows_sys::Win32::Networking::WinSock::{AF_INET, SOCKADDR, SOCKADDR_IN};

/// One IPv4 address of an interface.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InterfaceAddress {
    /// The name the person sees, such as `Ethernet`.
    pub interface: String,
    pub index: u32,
    pub address: Ipv4Addr,
    pub prefix_length: u8,
    pub up: bool,
    pub loopback: bool,
    /// Wi-Fi or Ethernet with a way out. A virtual switch that only joins the computer to its own
    /// virtual machines calls itself Ethernet too, and has no gateway.
    pub local_network: bool,
}

/// Every IPv4 address of every interface, in the order the system lists them.
pub fn interface_addresses() -> io::Result<Vec<InterfaceAddress>> {
    let Some(buffer) = read_table(|buffer, size| {
        let flags =
            GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER | GAA_FLAG_INCLUDE_GATEWAYS;
        // SAFETY: `buffer` has room for the `size` bytes the call is told about.
        unsafe { GetAdaptersAddresses(u32::from(AF_INET), flags, null_mut(), buffer.cast(), size) }
    })?
    else {
        return Ok(Vec::new());
    };
    let mut found = Vec::new();
    let mut next: *const IP_ADAPTER_ADDRESSES_LH = buffer.as_ptr().cast();
    // SAFETY: the system linked the entries inside `buffer`, which outlives every use of them; the
    // last one's link is null.
    while let Some(adapter) = unsafe { next.as_ref() } {
        next = adapter.Next;
        let kind = adapter.IfType;
        let local_network =
            matches!(kind, IF_TYPE_ETHERNET_CSMACD | IF_TYPE_IEEE80211) && !adapter.FirstGatewayAddress.is_null();
        // SAFETY: the name is a NUL-terminated string inside `buffer`.
        let interface = unsafe { wide_text(adapter.FriendlyName) };
        let mut unicast = adapter.FirstUnicastAddress;
        // SAFETY: as for the adapters.
        while let Some(entry) = unsafe { unicast.as_ref() } {
            unicast = entry.Next;
            // SAFETY: the address is inside `buffer` too.
            let Some(address) = (unsafe { ipv4(entry.Address.lpSockaddr) }) else { continue };
            found.push(InterfaceAddress {
                interface: interface.clone(),
                // SAFETY: every variant of the union is plain integers.
                index: unsafe { adapter.Anonymous1.Anonymous.IfIndex },
                address,
                prefix_length: entry.OnLinkPrefixLength,
                up: adapter.OperStatus == IfOperStatusUp,
                loopback: kind == IF_TYPE_SOFTWARE_LOOPBACK,
                local_network,
            });
        }
    }
    Ok(found)
}

/// The IPv4 nameservers of the interfaces in use, the preferred interface's first: the order the
/// system asks them in, where a VPN usually comes before the network that carries it.
pub fn nameservers() -> io::Result<Vec<Ipv4Addr>> {
    let Some(buffer) = read_table(|buffer, size| {
        let flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_UNICAST;
        // SAFETY: `buffer` has room for the `size` bytes the call is told about.
        unsafe { GetAdaptersAddresses(u32::from(AF_INET), flags, null_mut(), buffer.cast(), size) }
    })?
    else {
        return Ok(Vec::new());
    };
    let mut found = Vec::new();
    let mut next: *const IP_ADAPTER_ADDRESSES_LH = buffer.as_ptr().cast();
    // SAFETY: the system linked the entries inside `buffer`, which outlives every use of them; the
    // last one's link is null.
    while let Some(adapter) = unsafe { next.as_ref() } {
        next = adapter.Next;
        if adapter.OperStatus != IfOperStatusUp {
            continue;
        }
        let mut server = adapter.FirstDnsServerAddress;
        // SAFETY: as for the adapters.
        while let Some(entry) = unsafe { server.as_ref() } {
            server = entry.Next;
            // SAFETY: the address is inside `buffer` too.
            if let Some(address) = unsafe { ipv4(entry.Address.lpSockaddr) } {
                found.push((adapter.Ipv4Metric, address));
            }
        }
    }
    // Stable: the servers of one interface keep their order.
    found.sort_by_key(|(metric, _)| *metric);
    let mut servers = Vec::new();
    for (_, address) in found {
        if !servers.contains(&address) {
            servers.push(address);
        }
    }
    Ok(servers)
}

/// The IPv4 address of a socket address; `None` for another family.
///
/// # Safety
/// `socket` is null or points at a socket address the system wrote.
unsafe fn ipv4(socket: *const SOCKADDR) -> Option<Ipv4Addr> {
    // SAFETY: a socket address starts with its family; an `AF_INET` one is a `SOCKADDR_IN`.
    unsafe {
        if socket.is_null() || (*socket).sa_family != AF_INET {
            return None;
        }
        Some(Ipv4Addr::from(u32::from_be((*socket.cast::<SOCKADDR_IN>()).sin_addr.S_un.S_addr)))
    }
}

/// The process listening on the IPv4 TCP `port` of this computer.
pub fn listening_process(port: u16) -> io::Result<Option<u32>> {
    let Some(buffer) = read_table(|buffer, size| {
        // SAFETY: `buffer` has room for the `size` bytes the call is told about.
        unsafe { GetExtendedTcpTable(buffer, size, 0, u32::from(AF_INET), TCP_TABLE_OWNER_PID_LISTENER, 0) }
    })?
    else {
        return Ok(None);
    };
    let table: *const MIB_TCPTABLE_OWNER_PID = buffer.as_ptr().cast();
    // SAFETY: the system wrote the count and then that many rows inside `buffer`, aligned as `u64`.
    let rows: &[MIB_TCPROW_OWNER_PID] =
        unsafe { std::slice::from_raw_parts((&raw const (*table).table).cast(), (*table).dwNumEntries as usize) };
    // The port is in network order in the low half.
    Ok(rows.iter().find(|row| u16::from_be(row.dwLocalPort as u16) == port).map(|row| row.dwOwningPid))
}

/// Calls `read` with a buffer that grows until the table fits; `None` when the table is empty.
fn read_table(read: impl Fn(*mut core::ffi::c_void, &mut u32) -> u32) -> io::Result<Option<Vec<u64>>> {
    let mut size: u32 = 16 * 1024;
    // The table may grow between two calls, not forever.
    for _ in 0..8 {
        let mut buffer = vec![0_u64; (size as usize).div_ceil(size_of::<u64>())];
        match read(buffer.as_mut_ptr().cast(), &mut size) {
            NO_ERROR => return Ok(Some(buffer)),
            ERROR_NO_DATA => return Ok(None),
            ERROR_BUFFER_OVERFLOW | ERROR_INSUFFICIENT_BUFFER => size += 4 * 1024,
            error => return Err(io::Error::from_raw_os_error(error as i32)),
        }
    }
    Err(io::Error::other("the network table kept growing while it was read"))
}

/// The text at `start`, up to its NUL.
///
/// # Safety
/// `start` is null or points at a NUL-terminated UTF-16 string.
unsafe fn wide_text(start: *const u16) -> String {
    if start.is_null() {
        return String::new();
    }
    let mut length = 0;
    // SAFETY: the caller's string ends in a NUL, and nothing past it is read.
    unsafe {
        while *start.add(length) != 0 {
            length += 1;
        }
        String::from_utf16_lossy(std::slice::from_raw_parts(start, length))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_loopback_interface_is_listed() {
        let addresses = interface_addresses().unwrap();
        assert!(addresses.iter().any(|entry| entry.loopback && entry.address == Ipv4Addr::LOCALHOST), "{addresses:?}");
        assert!(addresses.iter().all(|entry| !entry.interface.is_empty() && entry.index != 0));
    }

    #[test]
    fn a_nameserver_is_listed_once() {
        let servers = nameservers().unwrap();
        let distinct: std::collections::HashSet<_> = servers.iter().collect();
        assert_eq!(distinct.len(), servers.len(), "{servers:?}");
        assert!(!servers.contains(&Ipv4Addr::UNSPECIFIED), "{servers:?}");
    }

    #[test]
    fn a_listener_is_found_by_its_port() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        assert_eq!(listening_process(port).unwrap(), Some(std::process::id()));
        drop(listener);
        assert_eq!(listening_process(port).unwrap(), None);
    }
}
