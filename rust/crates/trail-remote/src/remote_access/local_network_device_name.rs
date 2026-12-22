//! iOS 16+ hides the name the person gave their iPhone/iPad from apps, so a pairing request says
//! only "iPhone". The device still announces that name as its mDNS hostname
//! (`iPhone-de-Ada.local.`), which the system resolver does not return for an address: it takes an
//! explicit multicast PTR question for the reverse name, asked here.

use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr, SocketAddrV4, SocketAddrV6};
use std::time::Duration;

use socket2::{Domain, Protocol, Socket, Type};
use tokio::net::UdpSocket;
use trail_base::{ContinuousRuntimeClock, RuntimeClock};
use trail_logging::{Area, LogValue, Logger};

use crate::support::multicast_dns;
use crate::trail_remote_pairing::trail_remote_local_network::TrailRemoteLocalNetwork;

static LOG: Logger = Logger::new(Area::Daemon, "remote-access");

const MULTICAST_DNS_PORT: u16 = 5353;
const MULTICAST_DNS_GROUP_V4: Ipv4Addr = Ipv4Addr::new(224, 0, 0, 251);
const MULTICAST_DNS_GROUP_V6: Ipv6Addr = Ipv6Addr::new(0xFF02, 0, 0, 0, 0, 0, 0, 0xFB);

/// The device names the local network announces.
#[derive(Debug, Clone, Copy)]
pub struct LocalNetworkDeviceName;

impl LocalNetworkDeviceName {
    /// The whole budget for the multicast question; well under any pairing timeout.
    pub const DEFAULT_TIMEOUT: Duration = Duration::from_secs(1);

    /// The name the device at `address` announces on the local network, as a display name; `None`
    /// when nothing answered in time, the address is not a LAN one, or the answer is not usable.
    pub async fn resolve(address: Option<&str>, sent_name: &str, timeout: Duration) -> Option<String> {
        let address = address?;
        let (name, interface_index) = Self::reverse_target(address)?;
        let Some(hostname) = multicast_ptr_query(&name, interface_index, timeout).await else {
            LOG.debug("No local network name answered", &[("address", LogValue::private(address))]);
            return None;
        };
        Self::display_name(&hostname, sent_name)
    }

    /// `iPhone-de-Ada.local.` becomes `iPhone de Ada`. `None` for an empty label or one equal to
    /// what the device already sent.
    pub fn display_name(hostname: &str, sent_name: &str) -> Option<String> {
        let mut text = hostname.trim_matches(is_whitespace_or_newline);
        text = text.trim_end_matches('.');
        let suffix_start = text.len().saturating_sub(".local".len());
        if text.is_char_boundary(suffix_start) && text[suffix_start..].eq_ignore_ascii_case(".local") {
            text = &text[..suffix_start];
        }
        let label = text.split('.').find(|label| !label.is_empty())?;
        let name = label.replace('-', " ");
        let name = name.trim_matches(is_whitespace);
        let sent = sent_name.trim_matches(is_whitespace);
        if name.is_empty() || folded(name) == folded(sent) {
            return None;
        }
        Some(name.to_owned())
    }

    /// The reverse-lookup name and the interface a scope id names (`0` = any). Loopback and
    /// unspecified addresses have no device to ask: `None`.
    pub fn reverse_target(address: &str) -> Option<(String, u32)> {
        let mut text = address.trim_matches(['[', ']']);
        let mut interface_index = 0;
        if let Some((host, scope)) = text.split_once('%') {
            interface_index = scope.parse().unwrap_or_else(|_| trail_host::interface_index(scope));
            text = host;
        }
        if let Ok(v4) = text.parse::<Ipv4Addr>() {
            return reverse_ipv4(v4.octets()).map(|name| (name, interface_index));
        }
        let bytes = text.parse::<Ipv6Addr>().ok()?.octets();
        if bytes[..10].iter().all(|&byte| byte == 0) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            return reverse_ipv4([bytes[12], bytes[13], bytes[14], bytes[15]]).map(|name| (name, interface_index));
        }
        if bytes.iter().all(|&byte| byte == 0) || (bytes[..15].iter().all(|&byte| byte == 0) && bytes[15] == 1) {
            return None;
        }
        let nibbles: Vec<String> =
            bytes.iter().rev().flat_map(|byte| [format!("{:x}", byte & 0xF), format!("{:x}", byte >> 4)]).collect();
        Some((format!("{}.ip6.arpa.", nibbles.join(".")), interface_index))
    }
}

fn reverse_ipv4(octets: [u8; 4]) -> Option<String> {
    if octets[0] == 127 || octets == [0, 0, 0, 0] {
        return None;
    }
    let [a, b, c, d] = octets;
    Some(format!("{d}.{c}.{b}.{a}.in-addr.arpa."))
}

/// One multicast PTR question, asked on each local network interface (and on the scope's interface
/// for an IPv6 one); the first answer wins, and the deadline ends it.
async fn multicast_ptr_query(name: &str, interface_index: u32, timeout: Duration) -> Option<String> {
    let id = u16::try_from(getrandom::u32().ok()? & 0xFFFF).ok()?;
    let query = multicast_dns::ptr_query(id, name)?;
    let asking = async {
        let mut sockets = Vec::new();
        if let Some(socket) = ipv4_question(&query).await {
            sockets.push(socket);
        }
        if interface_index != 0
            && let Some(socket) = ipv6_question(&query, interface_index).await
        {
            sockets.push(socket);
        }
        if sockets.is_empty() {
            return None;
        }
        first_answer(&sockets, id, name).await
    };
    tokio::select! {
        answer = asking => answer,
        () = ContinuousRuntimeClock.sleep_for(timeout) => None,
    }
}

/// Sends `query` to the IPv4 group from one socket, out of every local network interface (or the
/// default one when there is none).
async fn ipv4_question(query: &[u8]) -> Option<UdpSocket> {
    let socket = udp_socket(Domain::IPV4, SocketAddr::from((Ipv4Addr::UNSPECIFIED, 0)))?;
    if let Err(error) = socket.set_multicast_ttl_v4(255) {
        LOG.debug("Multicast name question kept its default hop limit", &[("error", LogValue::error(&error))]);
    }
    let socket = UdpSocket::from_std(socket.into()).ok()?;
    let group = SocketAddr::V4(SocketAddrV4::new(MULTICAST_DNS_GROUP_V4, MULTICAST_DNS_PORT));
    let interfaces = TrailRemoteLocalNetwork::interface_addresses();
    let mut sent = false;
    if interfaces.is_empty() {
        sent = send(&socket, query, group).await;
    }
    for interface in interfaces {
        let Ok(address) = interface.address.parse::<Ipv4Addr>() else { continue };
        let chosen = socket2::SockRef::from(&socket).set_multicast_if_v4(&address);
        if let Err(error) = chosen {
            LOG.debug(
                "Multicast name question skipped an interface",
                &[("interface", LogValue::private(&interface.interface)), ("error", LogValue::error(&error))],
            );
            continue;
        }
        sent |= send(&socket, query, group).await;
    }
    sent.then_some(socket)
}

/// Sends `query` to the IPv6 group on the interface `interface_index`.
async fn ipv6_question(query: &[u8], interface_index: u32) -> Option<UdpSocket> {
    let socket = udp_socket(Domain::IPV6, SocketAddr::from((Ipv6Addr::UNSPECIFIED, 0)))?;
    if let Err(error) = socket.set_multicast_hops_v6(255) {
        LOG.debug("Multicast name question kept its default hop limit", &[("error", LogValue::error(&error))]);
    }
    let socket = UdpSocket::from_std(socket.into()).ok()?;
    let group = SocketAddr::V6(SocketAddrV6::new(MULTICAST_DNS_GROUP_V6, MULTICAST_DNS_PORT, 0, interface_index));
    send(&socket, query, group).await.then_some(socket)
}

fn udp_socket(domain: Domain, address: SocketAddr) -> Option<Socket> {
    let created = Socket::new(domain, Type::DGRAM, Some(Protocol::UDP)).and_then(|socket| {
        socket.set_nonblocking(true)?;
        socket.bind(&address.into())?;
        Ok(socket)
    });
    match created {
        Ok(socket) => Some(socket),
        Err(error) => {
            LOG.debug("Multicast name question has no socket", &[("error", LogValue::error(&error))]);
            None
        }
    }
}

async fn send(socket: &UdpSocket, query: &[u8], group: SocketAddr) -> bool {
    match socket.send_to(query, group).await {
        Ok(_) => true,
        Err(error) => {
            LOG.debug("Multicast name question was not sent", &[("error", LogValue::error(&error))]);
            false
        }
    }
}

/// The first PTR answer any of `sockets` receives for the question `id`.
async fn first_answer(sockets: &[UdpSocket], id: u16, name: &str) -> Option<String> {
    let receiving = sockets.iter().map(|socket| {
        Box::pin(async move {
            let mut buffer = vec![0u8; 9000];
            loop {
                let Ok((length, _)) = socket.recv_from(&mut buffer).await else { return None };
                if let Some(hostname) = multicast_dns::ptr_answer(&buffer[..length], id, name) {
                    return Some(hostname);
                }
            }
        })
    });
    let (answer, _, _) = futures_util::future::select_all(receiving).await;
    answer
}

/// Text compared the way two names are told apart without regard to case.
fn folded(text: &str) -> String {
    text.to_uppercase().to_lowercase()
}

/// The space separators and the tab.
fn is_whitespace(character: char) -> bool {
    matches!(u32::from(character), 0x9 | 0x20 | 0xA0 | 0x1680 | 0x2000..=0x200B | 0x202F | 0x205F | 0x3000)
}

/// The space separators, the tab and the line breaks.
fn is_whitespace_or_newline(character: char) -> bool {
    is_whitespace(character) || matches!(u32::from(character), 0xA..=0xD | 0x85 | 0x2028 | 0x2029)
}

#[cfg(test)]
mod reverse_target_tests {
    use super::*;

    #[test]
    fn reverse_names_for_ipv4_and_ipv6() {
        let name = |address: &str| LocalNetworkDeviceName::reverse_target(address).map(|(name, _)| name);
        assert_eq!(name("192.0.2.104").as_deref(), Some("104.2.0.192.in-addr.arpa."));
        assert_eq!(name("::ffff:10.0.0.2").as_deref(), Some("2.0.0.10.in-addr.arpa."));
        assert_eq!(name("127.0.0.1"), None);
        assert!(name("fe80::1%en0").is_some_and(|name| name.ends_with(".ip6.arpa.")));
    }
}
