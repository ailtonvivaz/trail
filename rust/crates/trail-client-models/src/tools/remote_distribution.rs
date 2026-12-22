//! Where a person gets Trail for the Mac: the one page Trail Remote shares (and hands off to a Mac
//! on the same Apple ID) when no Mac is paired. The page decides what to download.
//!
//! Trail for iPhone and iPad has no install link here: the pairing link (`gettrail.dev/pair`)
//! opens the app when it is installed and sends to the install page when it is not.

pub struct TrailRemoteDistribution;

impl TrailRemoteDistribution {
    pub const MAC_DOWNLOAD_URL: &'static str = "https://gettrail.dev";
}
