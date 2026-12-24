//! What the Mac's frameworks give this crate, off the Mac.

pub(crate) mod cms;
mod frame_resolvers;
pub(crate) mod network_browser;

pub use frame_resolvers::*;
pub use network_browser::{IosMdnsBrowser, IosOpenLocalNetworkPath};
