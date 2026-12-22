use trail_args::{Arg, arg_enum, arguments};

use crate::*;

arg_enum! {
    pub enum QuitSettingsSwitch {
        On = "on",
        Off = "off",
    }
}

arg_enum! {
    pub enum TrailQuitDevicesPolicy {
        Ask = "ask",
        ShutDown = "shutDown",
        KeepRunning = "keepRunning",
    }
}

arguments! {
    /// `trail quit-settings`: reads, or with options changes, what quitting does. The same document
    /// as Trail Desktop's Settings › General and the MCP's `get_quit_settings`/`set_quit_settings`.
    pub struct QuitSettingsCommand {
        keep_in_menu_bar: Option<QuitSettingsSwitch> = Arg::option().help("on|off: ⌘Q in Trail Desktop closes only the Desktop (on) or quits Trail completely (off)."),
        devices_on_quit: Option<TrailQuitDevicesPolicy> = Arg::option().help("ask|shutDown|keepRunning: the devices Trail started, when Trail quits completely."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl QuitSettingsCommand {
    pub fn command() -> Command {
        Command::new("quit-settings")
            .about("Read or change what quitting Trail does.")
            .discussion("With no option, prints the settings. --keep-in-menu-bar on (the default) makes Quit in Trail Desktop (⌘Q) close only the Desktop: Trail stays in the menu bar and the CLI and the MCP keep working; off makes it quit Trail completely, like Quit Trail Completely in the menu bar. --devices-on-quit says what happens to the devices Trail started when Trail quits completely: ask (Trail Desktop asks), shutDown or keepRunning. Trail Desktop shows every change at once.")
            .parses::<Self>()
    }
}

