use trail_args::{Arg, arg_enum, arguments};

use crate::*;

arg_enum! {
    pub enum ScreenReaderCommandGroupCaptionPanelChoice {
        On = "on",
        Off = "off",
    }
}

pub struct ScreenReaderCommandGroup;

impl ScreenReaderCommandGroup {
    pub fn command() -> Command {
        Command::new("screen-reader")
            .about("Drive the device's screen reader (VoiceOver, TalkBack) and read its cursor and speech.")
            .discussion("Commands: next, previous, first, last, activate, longPress, rotorNext, rotorPrevious, rotorDown, rotorUp, scrollUp, scrollDown, scrollLeft, scrollRight, escape, magicTap. Trail never turns the reader on or off by itself; what it changed is restored on `off`.")
            .subcommand(ScreenReaderCommandGroupStatus::command())
            .subcommand(ScreenReaderCommandGroupOn::command())
            .subcommand(ScreenReaderCommandGroupOff::command())
            .subcommand(ScreenReaderCommandGroupRate::command())
            .subcommand(ScreenReaderCommandGroupCaptionPanel::command())
            .subcommand(ScreenReaderCommandGroupDo::command())
            .subcommand(ScreenReaderCommandGroupMove::command())
            .subcommand(ScreenReaderCommandGroupRead::command())
    }
}

arguments! {
    pub struct ScreenReaderCommandGroupCommon {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

arguments! {
    pub struct ScreenReaderCommandGroupStatus {
        common: ScreenReaderCommandGroupCommon,
    }
}

impl ScreenReaderCommandGroupStatus {
    pub fn command() -> Command {
        Command::new("status")
            .about("Is the reader on, and which.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScreenReaderCommandGroupOn {
        common: ScreenReaderCommandGroupCommon,
        confirmation: TrailConfirmationOptions,
    }
}

impl ScreenReaderCommandGroupOn {
    pub fn command() -> Command {
        Command::new("on")
            .about("Turn the reader on.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScreenReaderCommandGroupOff {
        common: ScreenReaderCommandGroupCommon,
        confirmation: TrailConfirmationOptions,
    }
}

impl ScreenReaderCommandGroupOff {
    pub fn command() -> Command {
        Command::new("off")
            .about("Turn the reader off and restore what Trail changed.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScreenReaderCommandGroupCaptionPanel {
        choice: Option<ScreenReaderCommandGroupCaptionPanelChoice> = Arg::argument().help("on shows the panel, off hides it. Omit to read it."),
        common: ScreenReaderCommandGroupCommon,
    }
}

impl ScreenReaderCommandGroupCaptionPanel {
    pub fn command() -> Command {
        Command::new("caption-panel")
            .about("Read whether the reader shows what it says on the screen, or show or hide its caption panel.")
            .discussion("The reader's own caption panel is a strip at the bottom of the screen with what it says (VoiceOver on the iOS Simulator). It shows in screenshots and videos. It is the person's preference: Trail never restores it when the reader goes off.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScreenReaderCommandGroupRate {
        value: Option<String> = Arg::argument().help("The new rate in the reader's scale (\"60\", \"60%\", \"1.5\", \"1.5x\"). Omit to read it."),
        common: ScreenReaderCommandGroupCommon,
    }
}

impl ScreenReaderCommandGroupRate {
    pub fn command() -> Command {
        Command::new("rate")
            .about("Read the reader's speech rate, or set it with a value.")
            .discussion("The value is in the reader's own scale: VoiceOver in percent of its slider (0-100, 50 is the default and 100 the fastest), TalkBack as a multiple of the normal rate (1 is normal). `trail screen-reader rate` prints the scale and range the device offers. It is the person's preference: Trail never restores it when the reader goes off.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScreenReaderCommandGroupDo {
        name: String = Arg::argument().help("The command."),
        common: ScreenReaderCommandGroupCommon,
    }
}

impl ScreenReaderCommandGroupDo {
    pub fn command() -> Command {
        Command::new("do")
            .about("Run one command of the reader's family (next, previous, activate, rotorNext, scrollDown…).")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScreenReaderCommandGroupMove {
        element: Option<String> = Arg::option().help("The accessibility tree's id (e12) or an accessibility identifier."),
        x: Option<f64> = Arg::option().help("Normalized x (0...1); with --y."),
        y: Option<f64> = Arg::option().help("Normalized y (0...1); with --x."),
        common: ScreenReaderCommandGroupCommon,
    }
}

impl ScreenReaderCommandGroupMove {
    pub fn command() -> Command {
        Command::new("move")
            .about("Move the reader's cursor to an element (tree id or accessibility identifier) or a point.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScreenReaderCommandGroupRead {
        what: String = Arg::argument().help("cursor, speech or announcements."),
        since: Option<u64> = Arg::option().help("Only what came after this mark (the `next` of the previous read)."),
        common: ScreenReaderCommandGroupCommon,
    }
}

impl ScreenReaderCommandGroupRead {
    pub fn command() -> Command {
        Command::new("read")
            .about("Read the reader's cursor, its speech, or the app's announcements.")
            .parses::<Self>()
    }
}

