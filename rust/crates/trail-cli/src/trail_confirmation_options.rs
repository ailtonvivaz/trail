use trail_args::{Arg, arguments};

use crate::*;

arguments! {
    /// `--confirm`, for a command whose effect on the device needs the person's yes: the daemon
    /// answers `confirmation_required` until the call carries it. The command wraps its call in
    /// `TrailCallConfirmation::confirmed`.
    pub struct TrailConfirmationOptions {
        confirm: bool = Arg::flag().help(help::CONFIRM),
    }
}

