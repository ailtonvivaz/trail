//! Forwards the lines third-party libraries log through `tracing` into Trail's log, as
//! `vendor.<library>`.
//!
//! Trail's own code does not log through `tracing`: it has no notion of a private value. A library's
//! message is text Trail did not write (it can name a route, a host, a path), so a release build
//! hides it and keeps the level, the library and the line it came from. Only from `warning`: what a
//! library says below that is its internals. Its errors arrive as warnings: the failure that
//! matters is the one Trail reports.

use crate::{Area, LogValue, Logger};
use std::fmt::{Debug, Write};
use std::sync::Once;
use tracing::field::{Field, Visit};
use tracing::span::{Attributes, Id, Record};
use tracing::{Event, Level, Metadata, Subscriber};

/// One subscriber per process: the first installation wins, and a test harness may own another.
pub fn bridge_libraries() {
    static BRIDGED: Once = Once::new();
    BRIDGED.call_once(|| {
        if tracing::subscriber::set_global_default(LibraryLog).is_err() {
            Logger::new(Area::Vendor, "other").debug("Another subscriber already takes the libraries' lines", &[]);
        }
    });
}

struct LibraryLog;

#[derive(Default)]
struct Text(String);

impl Visit for Text {
    fn record_debug(&mut self, field: &Field, value: &dyn Debug) {
        let separator = if self.0.is_empty() { "" } else { " " };
        // Writing to a string cannot fail.
        let _ = if field.name() == "message" {
            write!(self.0, "{separator}{value:?}")
        } else {
            write!(self.0, "{separator}{}={value:?}", field.name())
        };
    }
}

impl Subscriber for LibraryLog {
    fn enabled(&self, metadata: &Metadata<'_>) -> bool {
        *metadata.level() <= Level::WARN
    }

    fn event(&self, event: &Event<'_>) {
        let metadata = event.metadata();
        // A closed set: a target is a library's text, never part of a category as it comes.
        let library = match metadata.target().split("::").next() {
            Some("hyper" | "hyper_util") => "hyper",
            Some("axum") => "axum",
            Some("h2" | "tonic") => "grpc",
            Some("rustls" | "tokio_rustls") => "tls",
            _ => "other",
        };
        let mut text = Text::default();
        event.record(&mut text);
        Logger::new(Area::Vendor, library).warning(
            "A library reported a problem",
            &[("text", LogValue::private(&text.0)), ("line", LogValue::public(metadata.line()))],
        );
    }

    fn new_span(&self, _: &Attributes<'_>) -> Id {
        Id::from_u64(1)
    }

    fn record(&self, _: &Id, _: &Record<'_>) {}
    fn record_follows_from(&self, _: &Id, _: &Id) {}
    fn enter(&self, _: &Id) {}
    fn exit(&self, _: &Id) {}
}
