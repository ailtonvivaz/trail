//! The `trail` an agent should start, and a warning when that path will not survive an update.
//!
//! One place decides it, for the CLI (`trail integrations`) and for every other surface alike.

use std::path::{Path, PathBuf};

use trail_logging::{Area, LogValue, Logger};

use super::channel::resolve_links;
use super::{NativeInstallation, TrailCommandLink, TrailCommandLinkState, TrailInstallationChannel};

static LOG: Logger = Logger::new(Area::Install, "stable-executable");

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrailStableExecutable {
    pub path: String,
    pub warning: Option<String>,
}

impl TrailStableExecutable {
    fn at(path: &Path) -> Self {
        Self { path: path.to_string_lossy().into_owned(), warning: None }
    }

    /// The stable path of this Trail, in this order: the native entry point, the managed command link when it points here; the
    /// path as invoked when it is a link that resolves here (Homebrew's `bin/trail`, the same in every
    /// version); Homebrew's own `bin/trail` when it links here; the physical path. Inside a Homebrew
    /// Cellar the physical path changes with each version, so when Homebrew's link is not there the
    /// answer carries a warning that names it.
    pub fn resolve(link: &TrailCommandLink, invoked: Option<&Path>, current: Option<&Path>) -> Self {
        if let Some(installation) = current.or(link.executable.as_deref()).and_then(NativeInstallation::for_executable)
        {
            return Self::at(&installation.launcher());
        }
        if link.state() == TrailCommandLinkState::PointsHere
            && let Some(location) = link.location()
        {
            return Self::at(&location);
        }
        let started = current
            .or(invoked)
            .map(Path::to_path_buf)
            .unwrap_or_else(|| PathBuf::from(std::env::args_os().next().unwrap_or_default()));
        let physical = resolve_links(&started);
        if let Some(invoked) = invoked
            && is_symbolic_link(invoked)
            && resolve_links(invoked) == physical
        {
            return Self::at(&std::path::absolute(invoked).unwrap_or_else(|_| invoked.to_path_buf()));
        }
        if let Some(stable) = TrailInstallationChannel::homebrew_stable_path(Some(&physical)) {
            // Homebrew relinks this path on every upgrade; the Cellar path under it is removed.
            if resolve_links(&stable) == physical {
                return Self::at(&stable);
            }
            let physical = physical.to_string_lossy().into_owned();
            let warning = format!(
                "{physical} changes with every Homebrew version, so the agent would lose Trail after an upgrade. \
                 Use {}, which Homebrew keeps, and connect again.",
                stable.display()
            );
            return Self { path: physical, warning: Some(warning) };
        }
        Self::at(&physical)
    }

    /// The stable path of the running Trail, read again on every call (the link can appear or change
    /// at any time).
    pub fn current() -> Self {
        let invoked = std::env::current_exe().ok();
        let current = invoked.as_deref().map(resolve_links);
        Self::resolve(&TrailCommandLink::current(), invoked.as_deref(), current.as_deref())
    }

    /// Installs the command link (`~/.local/bin/trail`, or `TRAIL_COMMAND_LINK_DIR`) when it is
    /// missing, then answers the stable path. Never fails: a link that cannot be installed (a
    /// development build without the override, a translocated app, Homebrew, something else already
    /// there) is logged and the answer falls back to the next path in `resolve`'s order.
    pub fn ensure_command_link(link: &TrailCommandLink, invoked: Option<&Path>, current: Option<&Path>) -> Self {
        if link.location().is_some()
            && link.state() == TrailCommandLinkState::Absent
            // Connecting an agent must not change which program a person's terminal starts.
            && !link.has_other_command()
            && link.executable.as_deref().and_then(NativeInstallation::for_executable).is_none()
            // Homebrew links the command itself, into a path that changes with each version.
            && TrailInstallationChannel::detect(link.executable.as_deref()) != TrailInstallationChannel::Homebrew
            && let Err(error) = link.install(false)
        {
            LOG.debug("Command link could not be installed", &[("reason", LogValue::private(&error))]);
        }
        Self::resolve(link, invoked, current)
    }
}

fn is_symbolic_link(path: &Path) -> bool {
    match std::fs::read_link(path) {
        Ok(_) => true,
        Err(error) => {
            // Not a link (or not there): the physical path answers instead.
            LOG.debug(
                "Invoked path is not a link",
                &[("path", LogValue::private(path.display())), ("reason", LogValue::private(&error))],
            );
            false
        }
    }
}
