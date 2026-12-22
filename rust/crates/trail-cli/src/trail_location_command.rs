use trail_args::{Arg, Parsing, arguments};

use crate::*;

pub struct LocationCommand;

impl LocationCommand {
    pub fn command() -> Command {
        Command::new("location")
            .about("Read, set, or clear a device's location; search places; manage saved places; drive a trip.")
            .subcommand(LocationCommandGet::command())
            .subcommand(LocationCommandSet::command())
            .subcommand(LocationCommandClear::command())
            .subcommand(LocationCommandSearch::command())
            .subcommand(LocationCommandPlaces::command())
            .subcommand(LocationCommandPlace::command())
            .subcommand(LocationCommandTrip::command())
    }
}

arguments! {
    pub struct LocationCommandSet {
        device: Option<String> = Arg::option().help(help::DEVICE),
        latitude: f64 = Arg::option().parsing(Parsing::Unconditional).help("Latitude from -90 through 90 degrees."),
        longitude: f64 = Arg::option().parsing(Parsing::Unconditional).help("Longitude from -180 through 180 degrees."),
        name: Option<String> = Arg::option().help("Name of the place, so the location is titled with it and remembered."),
        detail: Option<String> = Arg::option().help("Address line of the place (needs --name)."),
        place_id: Option<String> = Arg::option().help("Map resolver ID of the place, as search prints it (needs --name)."),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl LocationCommandSet {
    pub fn command() -> Command {
        Command::new("set")
            .about("Set a latitude and longitude on one device; ends a running trip.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct LocationCommandClear {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl LocationCommandClear {
    pub fn command() -> Command {
        Command::new("clear")
            .about("Clear the simulated location of one device.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct LocationCommandGet {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl LocationCommandGet {
    pub fn command() -> Command {
        Command::new("get")
            .about("Read the location of one device: its own fix when it reports one, else what Trail applied.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct LocationCommandSearch {
        query: String = Arg::argument().help("What to look for: a name or an address."),
        limit: Option<i64> = Arg::option().help("How many places to print, 1 through 10 (default 5)."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl LocationCommandSearch {
    pub fn command() -> Command {
        Command::new("search")
            .about("Find places by text, ranked near the device when one is named.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct LocationCommandPlaces {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl LocationCommandPlaces {
    pub fn command() -> Command {
        Command::new("places")
            .about("List the recent and pinned places.")
            .parses::<Self>()
    }
}

pub struct LocationCommandPlace;

impl LocationCommandPlace {
    pub fn command() -> Command {
        Command::new("place")
            .about("Save, pin, unpin, or delete a saved place.")
            .subcommand(LocationCommandPlaceSave::command())
            .subcommand(LocationCommandPlacePin::command())
            .subcommand(LocationCommandPlaceUnpin::command())
            .subcommand(LocationCommandPlaceDelete::command())
    }
}

arguments! {
    pub struct LocationCommandPlaceSave {
        name: String = Arg::option().help("Place name."),
        latitude: f64 = Arg::option().parsing(Parsing::Unconditional).help("Latitude from -90 through 90 degrees."),
        longitude: f64 = Arg::option().parsing(Parsing::Unconditional).help("Longitude from -180 through 180 degrees."),
        id: Option<String> = Arg::option().help("ID of the place to update. Omit to add a new place."),
        detail: Option<String> = Arg::option().help("Address line of the place."),
        place_id: Option<String> = Arg::option().help("Map resolver ID of the place, as search prints it."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl LocationCommandPlaceSave {
    pub fn command() -> Command {
        Command::new("save")
            .about("Save a place; with --id, update that place.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct LocationCommandPlacePin {
        id: String = Arg::argument().help("Place ID."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl LocationCommandPlacePin {
    pub fn command() -> Command {
        Command::new("pin")
            .about("Pin a place: it stays at the top and is never pruned from the recents.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct LocationCommandPlaceUnpin {
        id: String = Arg::argument().help("Place ID."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl LocationCommandPlaceUnpin {
    pub fn command() -> Command {
        Command::new("unpin")
            .about("Unpin a place: it goes back to the recents and can be pruned.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct LocationCommandPlaceDelete {
        id: String = Arg::argument().help("Place ID."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl LocationCommandPlaceDelete {
    pub fn command() -> Command {
        Command::new("delete")
            .about("Delete a saved place.")
            .parses::<Self>()
    }
}

pub struct LocationCommandTrip;

impl LocationCommandTrip {
    pub fn command() -> Command {
        Command::new("trip")
            .about("Drive one device to a place and control the trip; any client may control it.")
            .subcommand(LocationCommandTripStart::command())
            .subcommand(LocationCommandTripPause::command())
            .subcommand(LocationCommandTripResume::command())
            .subcommand(LocationCommandTripStop::command())
            .subcommand(LocationCommandTripStatus::command())
            .subcommand(LocationCommandTripConfigure::command())
    }
}

arguments! {
    pub struct LocationCommandTripStart {
        destination_words: Vec<String> = Arg::argument().parsing(Parsing::AllUnrecognized).help("Destination: latitude,longitude or text."),
        place_id: Option<String> = Arg::option().help("Map resolver ID of the destination, as search prints it."),
        mode: String = Arg::option().help("How the device travels: car, walk, run, or bike."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl LocationCommandTripStart {
    pub fn command() -> Command {
        Command::new("start")
            .about("Start a trip to a place; it replaces the device's running trip.")
            .discussion("The destination is latitude,longitude or free text (the first hit near the device wins; the output says which place was chosen). To choose first, run trail location search and pass the ID it prints with --place-id.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct LocationCommandTripStatus {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl LocationCommandTripStatus {
    pub fn command() -> Command {
        Command::new("status")
            .about("Read the trip of one device.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct LocationCommandTripConfigure {
        mode: String = Arg::option().help("car, walk, run, or bike."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl LocationCommandTripConfigure {
    pub fn command() -> Command {
        Command::new("configure")
            .about("Change how the trip travels (car, walk, run, or bike); only the speed changes.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct LocationCommandTripPause {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl LocationCommandTripPause {
    pub fn command() -> Command {
        Command::new("pause")
            .about("Pause the trip of one device.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct LocationCommandTripResume {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl LocationCommandTripResume {
    pub fn command() -> Command {
        Command::new("resume")
            .about("Resume the paused trip of one device.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct LocationCommandTripStop {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl LocationCommandTripStop {
    pub fn command() -> Command {
        Command::new("stop")
            .about("Stop the trip of one device.")
            .parses::<Self>()
    }
}

