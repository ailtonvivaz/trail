//! One installation per agent, with a directory for each independently discoverable skill.

use std::collections::HashMap;
use std::fmt;
use std::fs;
use std::io::{self, Write as _};
use std::path::{Component, Path, PathBuf};

use trail_logging::{Area, LogValue, Logger};

use crate::agent_integration::{self, Environment, RegistrationState, TrailAgent};
use crate::skill::{self, File, Package};

static LOG: Logger = Logger::new(Area::Mcp, "skill-installation");

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum State {
    NotInstalled,
    Installed,
    /// Trail's own skills that differ from this version (older, edited, a link from an earlier app)
    /// or an incomplete set. Installing replaces them.
    Outdated,
    /// Something at a skill's name that Trail didn't write: no marker, a file or a link elsewhere.
    Foreign(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Error {
    pub description: String,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.description)
    }
}

impl std::error::Error for Error {}

impl From<io::Error> for Error {
    fn from(error: io::Error) -> Self {
        Self {
            description: error.to_string(),
        }
    }
}

pub const MARKER_NAME: &str = ".trail-skill";
/// Only the marker's presence says the folder is Trail's; its text is for a person who finds it.
const MARKER_TEXT: &str = "Written by Trail; `trail integrations install-skill` replaces it.\n";

pub fn directory(agent: TrailAgent, home: &Path, environment: &Environment) -> PathBuf {
    agent.skills_directory(home, environment).join(skill::NAME)
}

pub fn state(agent: TrailAgent, home: &Path, environment: &Environment, files: &[File]) -> State {
    let parent = agent.skills_directory(home, environment);
    match inventory(&parent, files) {
        Ok((_, state)) => state,
        Err(error) => {
            LOG.debug(
                "Could not inspect installed skills",
                &[("error", LogValue::private(&error))],
            );
            State::Foreign("an inaccessible or unsafe skills directory".to_owned())
        }
    }
}

pub fn install(
    agent: TrailAgent,
    home: &Path,
    environment: &Environment,
    replacing_foreign: bool,
    files: &[File],
) -> Result<State, Error> {
    update(
        &agent.skills_directory(home, environment),
        files,
        false,
        replacing_foreign,
    )
}

pub fn remove(agent: TrailAgent, home: &Path, environment: &Environment) -> Result<State, Error> {
    update(
        &agent.skills_directory(home, environment),
        &skill::files(),
        true,
        false,
    )
}

/// Brings Trail's own outdated skills up to date for an agent registered to `trail_executable`, with
/// nothing to confirm. Leaves the agent alone when it has none of the skills (`NotInstalled`), when
/// its MCP server is registered to another Trail, and when something foreign is in the way. Returns
/// whether it installed.
pub fn update_if_outdated(
    agent: TrailAgent,
    home: &Path,
    environment: &Environment,
    trail_executable: &str,
) -> Result<bool, Error> {
    let files = skill::files();
    if agent_integration::state(agent, home, environment, trail_executable)
        != RegistrationState::Registered
        || state(agent, home, environment, &files) != State::Outdated
    {
        return Ok(false);
    }
    install(agent, home, environment, false, &files)?;
    Ok(true)
}

struct Entry {
    package: Package,
    path: PathBuf,
    state: State,
}

fn inventory(parent: &Path, files: &[File]) -> Result<(Vec<Entry>, State), Error> {
    for folder in [parent.parent(), Some(parent)].into_iter().flatten() {
        if let Some(kind) = file_type(folder)?
            && !kind.is_dir()
        {
            return Err(Error {
                description: format!(
                    "Expected a directory at {}. Trail leaves links and files alone.",
                    folder.display()
                ),
            });
        }
    }
    let mut entries = Vec::new();
    for package in skill::packages(files) {
        let path = parent.join(&package.name);
        let state = inspect(&path, &package)?;
        entries.push(Entry {
            package,
            path,
            state,
        });
    }
    let foreign = entries.iter().find_map(|entry| match &entry.state {
        State::Foreign(reason) => Some(format!("{} is {reason}", entry.package.name)),
        _ => None,
    });
    let state = if let Some(reason) = foreign {
        State::Foreign(reason)
    } else if entries
        .iter()
        .all(|entry| entry.state == State::NotInstalled)
    {
        State::NotInstalled
    } else if entries.iter().all(|entry| entry.state == State::Installed) {
        State::Installed
    } else {
        State::Outdated
    };
    Ok((entries, state))
}

/// What is at `path` itself, not following a link; `None` when nothing is.
fn file_type(path: &Path) -> io::Result<Option<fs::FileType>> {
    match fs::symlink_metadata(path) {
        Ok(metadata) => Ok(Some(metadata.file_type())),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

/// A user may have placed unrelated files here. Bound reads even if a marker is present.
fn contents(path: &Path) -> io::Result<Option<Vec<u8>>> {
    const LIMIT: u64 = 1_000_000;
    let metadata = fs::symlink_metadata(path)?;
    if !metadata.is_file() || metadata.len() > LIMIT {
        return Ok(None);
    }
    fs::read(path).map(Some)
}

/// A folder with Trail's marker, or a link into a `Trail.app` bundle, is Trail's whatever it holds:
/// it is `Installed` when it matches this version and `Outdated` otherwise. Anything else that
/// already has the name is `Foreign`.
fn inspect(path: &Path, package: &Package) -> Result<State, Error> {
    let Some(kind) = file_type(path)? else {
        return Ok(State::NotInstalled);
    };
    if kind.is_symlink() {
        return Ok(if points_into_trail_app(path) {
            State::Outdated
        } else {
            State::Foreign("a link to somewhere else".to_owned())
        });
    }
    if !kind.is_dir() {
        return Ok(State::Foreign("a file".to_owned()));
    }
    if !file_type(&path.join(MARKER_NAME))?.is_some_and(|kind| kind.is_file()) {
        return Ok(State::Foreign("a folder Trail didn't create".to_owned()));
    }

    // Only ordinary files in the skill and its references count; the files are compared directly.
    let mut actual: HashMap<String, Vec<u8>> = HashMap::new();
    for item in fs::read_dir(path)? {
        let item = item?;
        let name = item.file_name().to_string_lossy().into_owned();
        if name == MARKER_NAME {
            continue;
        }
        let item = item.path();
        if name == "references" && file_type(&item)?.is_some_and(|kind| kind.is_dir()) {
            for child in fs::read_dir(&item)? {
                let child = child?;
                let file = child.path();
                let Some(data) = markdown_contents(&file)? else {
                    return Ok(State::Outdated);
                };
                actual.insert(
                    format!("references/{}", child.file_name().to_string_lossy()),
                    data,
                );
            }
        } else {
            let Some(data) = markdown_contents(&item)? else {
                return Ok(State::Outdated);
            };
            actual.insert(name, data);
        }
    }
    let expected: HashMap<String, Vec<u8>> = package
        .files
        .iter()
        .map(|file| (file.path.clone(), file.markdown.clone().into_bytes()))
        .collect();
    Ok(if actual == expected {
        State::Installed
    } else {
        State::Outdated
    })
}

fn markdown_contents(path: &Path) -> io::Result<Option<Vec<u8>>> {
    if path.extension().is_none_or(|extension| extension != "md") {
        return Ok(None);
    }
    contents(path)
}

/// A link left by an earlier Trail app: its destination, even a missing one, is inside a `Trail.app`.
fn points_into_trail_app(link: &Path) -> bool {
    let destination = match fs::read_link(link) {
        Ok(destination) => destination,
        Err(error) => {
            LOG.debug(
                "Could not read a skill link",
                &[("error", LogValue::error(&error))],
            );
            return false;
        }
    };
    let target = link
        .parent()
        .map_or_else(|| destination.clone(), |parent| parent.join(&destination));
    let mut standardized: Vec<Component<'_>> = Vec::new();
    for component in target.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                standardized.pop();
            }
            other => standardized.push(other),
        }
    }
    standardized
        .iter()
        .any(|component| component.as_os_str() == "Trail.app")
}

/// Stage outside discovery, then move whole directories and links. The displaced content stays in
/// the staging folder only until the new set is in place (a failure moves it back), then it is
/// deleted. Never writes or deletes through a link and never merges into a directory supplied by the
/// agent.
fn update(
    parent: &Path,
    files: &[File],
    removing: bool,
    replacing_foreign: bool,
) -> Result<State, Error> {
    let (entries, state) = inventory(parent, files)?;
    if let State::Foreign(reason) = &state
        && !replacing_foreign
    {
        return Err(Error {
            description: format!(
                "{reason} in {}. Trail left the skills unchanged.",
                parent.display()
            ),
        });
    }
    let goal = if removing {
        State::NotInstalled
    } else {
        State::Installed
    };
    let changes: Vec<&Entry> = entries.iter().filter(|entry| entry.state != goal).collect();
    if changes.is_empty() {
        return Ok(goal);
    }

    fs::create_dir_all(parent)?;
    let staging = parent
        .parent()
        .unwrap_or(parent)
        .join(format!(".trail-staging-{}", uuid::Uuid::new_v4()));
    fs::create_dir(&staging)?;
    let mut moves: Vec<(PathBuf, PathBuf)> = Vec::new();
    let outcome = (|| -> Result<(), Error> {
        let mut shift = |from: PathBuf, to: PathBuf| -> io::Result<()> {
            fs::rename(&from, &to)?;
            moves.push((from, to));
            Ok(())
        };
        if !removing {
            for entry in &changes {
                write(
                    &entry.package,
                    &staging.join(format!("new-{}", entry.package.name)),
                )?;
            }
        }
        for entry in &changes {
            if entry.state != State::NotInstalled {
                shift(entry.path.clone(), staging.join(&entry.package.name))?;
            }
            if !removing {
                shift(
                    staging.join(format!("new-{}", entry.package.name)),
                    entry.path.clone(),
                )?;
            }
        }
        Ok(())
    })();
    if let Err(failure) = outcome {
        for (from, to) in moves.iter().rev() {
            if let Err(error) = fs::rename(to, from) {
                LOG.debug(
                    "Could not restore a skill folder",
                    &[("error", LogValue::error(&error))],
                );
                return Err(Error {
                    description: format!(
                        "Could not restore the skills. Check {} and {}.",
                        staging.display(),
                        parent.display()
                    ),
                });
            }
        }
        clean(&staging);
        return Err(failure);
    }
    clean(&staging);
    Ok(goal)
}

fn write(package: &Package, folder: &Path) -> io::Result<()> {
    let create = |path: &Path, text: &str| -> io::Result<()> {
        fs::File::create_new(path)?.write_all(text.as_bytes())
    };
    for file in &package.files {
        let path = file
            .path
            .split('/')
            .fold(folder.to_path_buf(), |path, part| path.join(part));
        if let Some(directory) = path.parent() {
            fs::create_dir_all(directory)?;
        }
        create(&path, &file.markdown)?;
    }
    create(&folder.join(MARKER_NAME), MARKER_TEXT)
}

fn clean(path: &Path) {
    if let Err(error) = fs::remove_dir_all(path) {
        LOG.debug(
            "Could not remove skill staging folder",
            &[("error", LogValue::private(&error))],
        );
    }
}
