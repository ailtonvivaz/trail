//! The kernel's own notifications of link and address changes (rtnetlink).

use std::io;
use std::os::fd::{AsRawFd, OwnedFd};

use nix::errno::Errno;
use nix::net::if_::InterfaceFlags;
use nix::sys::socket::{AddressFamily, MsgFlags, NetlinkAddr, SockFlag, SockProtocol, SockType, bind, recv, socket};
use tokio::io::Interest;
use tokio::io::unix::AsyncFd;
use trail_base::{Buffering, EventStream, OwnedTask, event_stream};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "network-path");

/// `RTMGRP_LINK`, `RTMGRP_IPV4_IFADDR` and `RTMGRP_IPV6_IFADDR`.
const LINK_AND_ADDRESS_CHANGES: u32 = 0x1 | 0x10 | 0x100;

pub(crate) fn reachability() -> Option<EventStream<bool>> {
    let notifications = match subscribe() {
        Ok(notifications) => notifications,
        Err(error) => {
            LOG.debug("Network changes cannot be watched", &[("error", LogValue::error(&error))]);
            return None;
        }
    };
    let (sender, stream) = event_stream(Buffering::Newest(1));
    let updates = sender.clone();
    // Subscribed before this first reading, so no change falls in between.
    let mut last = is_reachable();
    updates.send(last);
    let task = OwnedTask::spawn(async move {
        loop {
            if let Err(error) = changed(&notifications).await {
                LOG.debug("Network changes are not watched anymore", &[("error", LogValue::error(&error))]);
                return;
            }
            let reachable = is_reachable();
            if reachable != last {
                last = reachable;
                updates.send(reachable);
            }
        }
    });
    sender.on_termination(move |_| drop(task));
    Some(stream)
}

fn subscribe() -> io::Result<AsyncFd<OwnedFd>> {
    let flags = SockFlag::SOCK_CLOEXEC | SockFlag::SOCK_NONBLOCK;
    let notifications = socket(AddressFamily::Netlink, SockType::Raw, flags, SockProtocol::NetlinkRoute)?;
    bind(notifications.as_raw_fd(), &NetlinkAddr::new(0, LINK_AND_ADDRESS_CHANGES))?;
    // The socket is owned until it is dropped, which is all `AsyncFd` needs to stay sound.
    #[allow(deprecated)]
    AsyncFd::with_interest(notifications, Interest::READABLE)
}

/// Waits for a notification and drops all that arrived: the interfaces are read again anyway.
async fn changed(notifications: &AsyncFd<OwnedFd>) -> io::Result<()> {
    let mut ready = notifications.readable().await?;
    let mut discarded = [0; 8_192];
    loop {
        match recv(ready.get_inner().as_raw_fd(), &mut discarded, MsgFlags::empty()) {
            // The kernel dropped notifications because this socket was full: still a change.
            Ok(_) | Err(Errno::ENOBUFS | Errno::EINTR) => {}
            Err(Errno::EAGAIN) => break,
            Err(error) => return Err(error.into()),
        }
    }
    ready.clear_ready();
    Ok(())
}

/// Whether an interface other than the loopback one is running with an IP address.
fn is_reachable() -> bool {
    let interfaces = match nix::ifaddrs::getifaddrs() {
        Ok(interfaces) => interfaces,
        Err(error) => {
            // Unknown is not offline: a download that fails says so itself.
            LOG.debug("Interface addresses could not be read", &[("error", LogValue::error(&error))]);
            return true;
        }
    };
    let running = InterfaceFlags::IFF_UP | InterfaceFlags::IFF_RUNNING;
    interfaces
        .filter(|entry| entry.flags.contains(running) && !entry.flags.contains(InterfaceFlags::IFF_LOOPBACK))
        .filter_map(|entry| entry.address)
        .any(|address| address.as_sockaddr_in().is_some() || address.as_sockaddr_in6().is_some())
}
