//! A command of the tree.

use crate::error::Failure;
use crate::parse::Matches;
use crate::spec::Arg;

/// Turns the parsed values into what the program runs.
pub type Build<T> = fn(&Matches<'_>) -> Result<T, Failure>;

#[derive(Debug)]
pub struct Command<T> {
    pub name: &'static str,
    pub about: &'static str,
    pub discussion: &'static str,
    pub version: String,
    pub args: Vec<Arg>,
    pub subcommands: Vec<Command<T>>,
    pub default_subcommand: Option<&'static str>,
    pub visible: bool,
    /// Absent on a command that only groups others: running it prints its help.
    pub build: Option<Build<T>>,
}

impl<T> Command<T> {
    pub fn new(name: &'static str) -> Self {
        Command {
            name,
            about: "",
            discussion: "",
            version: String::new(),
            args: Vec::new(),
            subcommands: Vec::new(),
            default_subcommand: None,
            visible: true,
            build: None,
        }
    }

    #[must_use]
    pub fn about(mut self, about: &'static str) -> Self {
        self.about = about;
        self
    }

    #[must_use]
    pub fn discussion(mut self, discussion: &'static str) -> Self {
        self.discussion = discussion;
        self
    }

    #[must_use]
    pub fn version(mut self, version: impl Into<String>) -> Self {
        self.version = version.into();
        self
    }

    #[must_use]
    pub fn subcommand(mut self, command: Command<T>) -> Self {
        self.subcommands.push(command);
        self
    }

    #[must_use]
    pub fn subcommands(mut self, commands: impl IntoIterator<Item = Command<T>>) -> Self {
        self.subcommands.extend(commands);
        self
    }

    #[must_use]
    pub fn default_subcommand(mut self, name: &'static str) -> Self {
        self.default_subcommand = Some(name);
        self
    }

    /// Runs, leaving the values it declares to `build`.
    #[must_use]
    pub fn runs(mut self, args: Vec<Arg>, build: Build<T>) -> Self {
        self.args = args;
        self.build = Some(build);
        self
    }

    pub(crate) fn child(&self, name: &str) -> Option<&Command<T>> {
        self.subcommands.iter().find(|c| c.name == name)
    }
}
