use async_trait::async_trait;
use trail_api as api;
use trail_args::{Arg, Parsing, arguments};
use trail_client::Refusal;
use trail_client::TrailCallConfirmation;
use trail_client_models::{
    LocationAppliedProvenance, LocationAppliedState, LocationCoordinates, LocationPlace, LocationPlacesSnapshot,
    LocationReadbackResult, LocationSearchResult, LocationTravelMode, LocationTripDestination, LocationTripPhase,
    LocationTripStatus,
};
use uuid::Uuid;

use crate::environment::CommandEnvironment;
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
        Command::new("set").about("Set a latitude and longitude on one device; ends a running trip.").parses::<Self>()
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
        Command::new("clear").about("Clear the simulated location of one device.").parses::<Self>()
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
        Command::new("search").about("Find places by text, ranked near the device when one is named.").parses::<Self>()
    }
}

arguments! {
    pub struct LocationCommandPlaces {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl LocationCommandPlaces {
    pub fn command() -> Command {
        Command::new("places").about("List the recent and pinned places.").parses::<Self>()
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
        Command::new("save").about("Save a place; with --id, update that place.").parses::<Self>()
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
        Command::new("unpin").about("Unpin a place: it goes back to the recents and can be pruned.").parses::<Self>()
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
        Command::new("delete").about("Delete a saved place.").parses::<Self>()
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
        Command::new("status").about("Read the trip of one device.").parses::<Self>()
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
        Command::new("pause").about("Pause the trip of one device.").parses::<Self>()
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
        Command::new("resume").about("Resume the paused trip of one device.").parses::<Self>()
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
        Command::new("stop").about("Stop the trip of one device.").parses::<Self>()
    }
}

/// Place names and addresses come from a map service or another client: printed terminal-safe.
fn place_text(place: &LocationPlace) -> String {
    let text = match &place.detail {
        Some(detail) => format!("{}, {detail}", place.name),
        None => place.name.clone(),
    };
    terminal_safe_log_text(&text, false)
}

fn coordinates_text(coordinates: &LocationCoordinates) -> String {
    format!("{},{}", swift_double(coordinates.latitude), swift_double(coordinates.longitude))
}

fn state_text(result: &LocationReadbackResult) -> String {
    match &result.state {
        LocationAppliedState::Set { coordinates, provenance, .. } => {
            let source = if *provenance == LocationAppliedProvenance::Trip { " (trip)" } else { "" };
            let title = result.place.as_ref().map(|place| format!("{} ", place_text(place))).unwrap_or_default();
            format!("Location: {title}{}{source}", coordinates_text(coordinates))
        }
        LocationAppliedState::Cleared { .. } => "Location: not set".to_owned(),
    }
}

fn search_text(result: &LocationSearchResult) -> String {
    let lines: Vec<String> = result
        .places
        .iter()
        .map(|place| {
            let id = place
                .place_id
                .as_ref()
                .map(|id| format!("\t{}", terminal_safe_log_text(id, false)))
                .unwrap_or_default();
            format!("{}\t{}{id}", coordinates_text(&place.coordinates), place_text(place))
        })
        .collect();
    if lines.is_empty() { "No places found.".to_owned() } else { lines.join("\n") }
}

fn places_text(library: &LocationPlacesSnapshot) -> String {
    let places: Vec<String> = library
        .places
        .iter()
        .map(|saved| {
            let kind = if saved.pinned { "pinned" } else { "recent" };
            format!(
                "place\t{}\t{kind}\t{}\t{}",
                saved.id.to_string().to_uppercase(),
                coordinates_text(&saved.coordinates),
                place_text(&saved.place())
            )
        })
        .collect();
    if places.is_empty() { "No saved places.".to_owned() } else { places.join("\n") }
}

pub(crate) fn location_trip_text(status: &LocationTripStatus) -> String {
    let mut line = format!("Trip: {}", status.phase.as_str());
    if let Some(destination) = &status.destination {
        line += &format!(" to {}", place_text(destination));
    }
    if let Some(mode) = status.mode {
        line += &format!(" by {}", mode.as_str());
    }
    if matches!(status.phase, LocationTripPhase::Playing | LocationTripPhase::Paused) {
        let percent = (status.fraction_completed * 100.0).round() as i64;
        line += &format!(", {percent}%, {} m left", status.remaining_meters.round() as i64);
        if let Some(seconds) = status.remaining_seconds {
            line += &format!(", ETA {} min", (seconds / 60.0).ceil() as i64);
        }
    }
    if let Some(failure) = &status.failure_description {
        line += &format!(" ({})", terminal_safe_log_text(failure, false));
    }
    line
}

/// `latitude,longitude`, or free text.
fn trip_destination(value: &str) -> Operation<LocationTripDestination> {
    let parts: Vec<&str> = value.split(',').collect();
    if let [latitude, longitude] = parts.as_slice()
        && let (Ok(latitude), Ok(longitude)) = (latitude.trim().parse::<f64>(), longitude.trim().parse::<f64>())
    {
        return Ok(LocationTripDestination::Coordinates(LocationCoordinates::new(latitude, longitude)?));
    }
    Ok(LocationTripDestination::Query(value.to_owned()))
}

/// An unrecognized `-option` swallowed by the destination is a typo, not a place.
fn swallowed_option(destination: &str) -> Option<&str> {
    let coordinates = destination.split(',').map(str::trim).filter(|part| part.parse::<f64>().is_ok()).count() == 2
        && destination.matches(',').count() == 1;
    (destination.starts_with('-') && !coordinates).then(|| destination.split(' ').next().unwrap_or(destination))
}

fn place_identifier(value: &str) -> Result<Uuid, CommandFailure> {
    Uuid::parse_str(value)
        .ok()
        .filter(|_| value.len() == 36)
        .ok_or_else(|| CommandFailure::Usage(format!("{value} is not a place ID.")))
}

fn travel_mode(name: &str) -> Result<api::LocationTravelMode, CommandFailure> {
    LocationTravelMode::from_raw(name)
        .map(Into::into)
        .ok_or_else(|| CommandFailure::Usage("--mode must be car, walk, run, or bike.".to_owned()))
}

#[async_trait]
impl TrailRun for LocationCommandSet {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "location set";
        if self.name.is_none() && (self.detail.is_some() || self.place_id.is_some()) {
            return Err(CommandFailure::Usage("--detail and --place-id need --name.".to_owned()));
        }
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let coordinates = LocationCoordinates::new(self.latitude, self.longitude)?;
            let place = self.name.as_ref().map(|name| LocationPlace {
                name: name.clone(),
                detail: self.detail.clone(),
                coordinates,
                place_id: self.place_id.clone(),
            });
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = TrailCallConfirmation::confirmed(
                self.confirmation.confirm,
                environment.set_location(&selected, self.latitude, self.longitude, place),
            )
            .await?;
            let human = format!(
                "Location set to {},{} on {selected}.",
                swift_double(self.latitude),
                swift_double(self.longitude)
            );
            output.success(COMMAND, &result, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for LocationCommandClear {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "location clear";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.clear_location(&selected).await?;
            let human = format!("Simulated location cleared on {selected}.");
            output.success(COMMAND, &result, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for LocationCommandGet {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "location get";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.location().current(&selected).await?;
            output.success(COMMAND, &result, self.json, &state_text(&result))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for LocationCommandSearch {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "location search";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            // The device only ranks the results: without --device, the search still runs.
            let selected = self.device.as_deref().map(|device| select_device(Some(device), environment)).transpose()?;
            let result = environment.location().search(&self.query, selected.as_deref(), self.limit).await?;
            output.success(COMMAND, &result, self.json, &search_text(&result))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for LocationCommandPlaces {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "location places";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let library = environment.location().places().await?;
            output.success(COMMAND, &library, self.json, &places_text(&library))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for LocationCommandPlaceSave {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "location place save";
        let coordinates = LocationCoordinates::new(self.latitude, self.longitude)
            .map_err(|error| refused_before_running(environment, &Refusal::into_client(error)))?;
        let id = self.id.as_deref().map(place_identifier).transpose()?;
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let library = environment
                .location()
                .save_place(id, &self.name, self.detail.as_deref(), coordinates, self.place_id.as_deref(), None)
                .await?;
            let human = format!("Place {} saved.\n{}", self.name, places_text(&library));
            output.success(COMMAND, &library, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

async fn set_pinned(
    id: &str,
    pinned: bool,
    command: &str,
    json: bool,
    environment: &dyn CommandEnvironment,
) -> Result<(), CommandFailure> {
    let id = place_identifier(id)?;
    let output = TrailCommandOutput::new(environment);
    let outcome: Operation = async {
        let library = environment.location().set_place_pinned(id, pinned).await?;
        let verb = if pinned { "pinned" } else { "unpinned" };
        let human = format!("Place {verb}.\n{}", places_text(&library));
        output.success(command, &library, json, &human)
    }
    .await;
    output.finish(command, json, outcome)
}

#[async_trait]
impl TrailRun for LocationCommandPlacePin {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        set_pinned(&self.id, true, "location place pin", self.json, environment).await
    }
}

#[async_trait]
impl TrailRun for LocationCommandPlaceUnpin {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        set_pinned(&self.id, false, "location place unpin", self.json, environment).await
    }
}

#[async_trait]
impl TrailRun for LocationCommandPlaceDelete {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "location place delete";
        let id = place_identifier(&self.id)?;
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let library = environment.location().delete_place(id).await?;
            let human = format!("Place deleted.\n{}", places_text(&library));
            output.success(COMMAND, &library, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for LocationCommandTripStart {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "location trip start";
        let mode = travel_mode(&self.mode)?;
        let destination = (!self.destination_words.is_empty()).then(|| self.destination_words.join(" "));
        if destination.is_none() == self.place_id.is_none() {
            return Err(CommandFailure::Usage("Give exactly one destination: the argument or --place-id.".to_owned()));
        }
        if let Some(option) = destination.as_deref().and_then(swallowed_option) {
            return Err(CommandFailure::Usage(format!("Unknown option {option}.")));
        }
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let target = match (&self.place_id, &destination) {
                (Some(id), _) => LocationTripDestination::PlaceId(id.clone()),
                (None, destination) => trip_destination(destination.as_deref().unwrap_or_default())?,
            };
            let status = TrailCallConfirmation::confirmed(
                self.confirmation.confirm,
                environment.location().start_trip(&selected, target, mode),
            )
            .await?;
            output.success(COMMAND, &status, self.json, &location_trip_text(&status))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for LocationCommandTripStatus {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "location trip status";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let status = environment.location().trip(&selected).await?;
            output.success(COMMAND, &status, self.json, &location_trip_text(&status))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

/// Pause, resume, stop and configure share one path: select the device, control, print the trip.
async fn control_trip(
    command: &str,
    action: api::LocationTripControlAction,
    mode: Option<api::LocationTravelMode>,
    device: Option<&str>,
    json: bool,
    environment: &dyn CommandEnvironment,
) -> Result<(), CommandFailure> {
    let output = TrailCommandOutput::new(environment);
    let outcome: Operation = async {
        let selected = select_device(device, environment)?;
        let status = environment.location().control_trip(&selected, action, mode).await?;
        output.success(command, &status, json, &location_trip_text(&status))
    }
    .await;
    output.finish(command, json, outcome)
}

#[async_trait]
impl TrailRun for LocationCommandTripConfigure {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let mode = travel_mode(&self.mode)?;
        let action = api::LocationTripControlAction::Configure;
        control_trip("location trip configure", action, Some(mode), self.device.as_deref(), self.json, environment)
            .await
    }
}

#[async_trait]
impl TrailRun for LocationCommandTripPause {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let action = api::LocationTripControlAction::Pause;
        control_trip("location trip pause", action, None, self.device.as_deref(), self.json, environment).await
    }
}

#[async_trait]
impl TrailRun for LocationCommandTripResume {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let action = api::LocationTripControlAction::Resume;
        control_trip("location trip resume", action, None, self.device.as_deref(), self.json, environment).await
    }
}

#[async_trait]
impl TrailRun for LocationCommandTripStop {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let action = api::LocationTripControlAction::Stop;
        control_trip("location trip stop", action, None, self.device.as_deref(), self.json, environment).await
    }
}
