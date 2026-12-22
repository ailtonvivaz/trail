use trail_args::{Arg, arguments};

use crate::*;

arguments! {
    pub struct StreamCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        duration_seconds: Option<f64> = Arg::option().long("duration").alias("duration-seconds").help("Stop after this positive number of seconds (default: 5)."),
        json: bool = Arg::flag().help("Emit stream events as NDJSON."),
    }
}

impl StreamCommand {
    pub fn command() -> Command {
        Command::new("stream")
            .about("Observe the encoded screen stream without decoding or saving it.")
            .parses::<Self>()
    }
}

