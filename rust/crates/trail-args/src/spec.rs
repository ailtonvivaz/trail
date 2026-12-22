//! The declaration of a command: its names, texts, arguments and subcommands.

/// How an argument is given on the command line.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ArgKind {
    /// `--name` with no value.
    Flag,
    /// `--name <value>`.
    Option,
    /// A value at a position.
    Positional,
}

/// How an option or a repeating positional takes its values.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Parsing {
    /// The next element, when it is a value.
    Default,
    /// The next element, even when it looks like an option.
    Unconditional,
    /// Every value up to the next option.
    UpToNextOption,
    /// Positional only: also everything no other argument recognized.
    AllUnrecognized,
}

/// The name of a named argument.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum Name {
    Long(String),
    Short(char),
    LongSingleDash(String),
}

impl Name {
    pub fn synopsis(&self) -> String {
        match self {
            Name::Long(name) => format!("--{name}"),
            Name::Short(name) => format!("-{name}"),
            Name::LongSingleDash(name) => format!("-{name}"),
        }
    }

    /// The name without its dashes.
    pub fn value(&self) -> String {
        match self {
            Name::Long(name) | Name::LongSingleDash(name) => name.clone(),
            Name::Short(name) => name.to_string(),
        }
    }
}

/// One argument of a command. A declaration starts with [`Arg::flag`], [`Arg::option`] or
/// [`Arg::argument`]; the field it is declared on completes the name, the type and the value list.
#[derive(Clone, Debug)]
pub struct Arg {
    /// Identifies the parsed value; both flags of an inversion share it.
    pub key: &'static str,
    pub kind: ArgKind,
    pub names: Vec<Name>,
    pub help: &'static str,
    pub value_name: String,
    pub default: Option<String>,
    pub values: &'static [&'static str],
    pub parsing: Parsing,
    pub optional: bool,
    pub repeating: bool,
    pub visible: bool,
    pub joined_short: bool,
    pub section: &'static str,
    /// Whether a text is a value of the argument's type.
    pub(crate) accepts: fn(&str) -> bool,
    /// `Some` for a `--name`/`--no-name` pair: which side this argument is.
    pub(crate) switch: Option<bool>,
    pub(crate) required: bool,
    /// Long names listed after the field's own.
    pub(crate) aliases: Vec<String>,
    /// Set by `inversion`, expanded into the pair when the field is declared.
    pub(crate) inversion: bool,
    /// Set by `help_flag`: listed once with the other names of the same key.
    pub(crate) composite: bool,
}

impl Arg {
    fn new(kind: ArgKind) -> Self {
        Arg {
            key: "",
            kind,
            names: Vec::new(),
            help: "",
            value_name: String::new(),
            default: None,
            values: &[],
            parsing: Parsing::Default,
            optional: false,
            repeating: false,
            visible: true,
            joined_short: false,
            section: "",
            accepts: |_| true,
            switch: None,
            required: false,
            aliases: Vec::new(),
            inversion: false,
            composite: false,
        }
    }

    pub fn flag() -> Self {
        Arg::new(ArgKind::Flag)
    }

    pub fn option() -> Self {
        Arg::new(ArgKind::Option)
    }

    pub fn argument() -> Self {
        Arg::new(ArgKind::Positional)
    }

    #[must_use]
    pub fn help(mut self, help: &'static str) -> Self {
        self.help = help;
        self
    }

    #[must_use]
    pub fn default_value(mut self, value: impl ToString) -> Self {
        self.default = Some(value.to_string());
        self
    }

    /// Replaces the long name taken from the field.
    #[must_use]
    pub fn long(mut self, name: &str) -> Self {
        self.names.retain(|n| !matches!(n, Name::Long(_)));
        self.names.push(Name::Long(name.to_owned()));
        self
    }

    /// Adds another long name after the first.
    #[must_use]
    pub fn alias(mut self, name: &str) -> Self {
        self.aliases.push(name.to_owned());
        self
    }

    /// A repeating argument that needs at least one value.
    #[must_use]
    pub fn required(mut self) -> Self {
        self.required = true;
        self
    }

    /// Adds a short name; with `joined`, `-n5` reads `5` as its value.
    #[must_use]
    pub fn short(mut self, name: char, joined: bool) -> Self {
        self.names.insert(0, Name::Short(name));
        self.joined_short = joined;
        self
    }

    #[must_use]
    pub fn value_name(mut self, name: &str) -> Self {
        self.value_name = name.to_owned();
        self
    }

    #[must_use]
    pub fn parsing(mut self, parsing: Parsing) -> Self {
        self.parsing = parsing;
        self
    }

    /// A boolean flag given as `--name` or `--no-name`.
    #[must_use]
    pub fn inversion(mut self) -> Self {
        self.inversion = true;
        self
    }

    /// Accepted on the command line but left out of help and suggestions.
    #[must_use]
    pub fn hidden(mut self) -> Self {
        self.visible = false;
        self
    }

    /// The title of the help section the argument is listed under.
    #[must_use]
    pub fn section(mut self, title: &'static str) -> Self {
        self.section = title;
        self
    }

    /// The name used to show the argument: the first long name.
    pub fn preferred_name(&self) -> Option<&Name> {
        self.names
            .iter()
            .find(|n| !matches!(n, Name::Short(_)))
            .or_else(|| self.names.first())
    }

    fn unadorned_synopsis(&self) -> String {
        match self.kind {
            ArgKind::Positional => format!("<{}>", self.value_name),
            kind => {
                let name = self.preferred_name().map(Name::synopsis).unwrap_or_default();
                if kind == ArgKind::Option {
                    format!("{name} <{}>", self.value_name)
                } else {
                    name
                }
            }
        }
    }

    /// `[--name <value> ...]` as the usage line writes it.
    pub(crate) fn synopsis(&self) -> String {
        let mut synopsis = self.unadorned_synopsis();
        if self.repeating {
            synopsis.push_str(" ...");
        }
        if self.optional {
            synopsis = format!("[{synopsis}]");
        }
        synopsis
    }

    pub(crate) fn required_synopsis(&self) -> String {
        let mut required = self.clone();
        required.optional = false;
        required.synopsis()
    }

    pub(crate) fn help_label(&self) -> String {
        match self.kind {
            ArgKind::Positional => format!("<{}>", self.value_name),
            kind => {
                let mut names: Vec<&Name> =
                    self.names.iter().filter(|n| matches!(n, Name::Short(_))).collect();
                names.extend(self.names.iter().filter(|n| !matches!(n, Name::Short(_))));
                let joined = names.iter().map(|n| n.synopsis()).collect::<Vec<_>>().join(", ");
                if kind == ArgKind::Option {
                    format!("{joined} <{}>", self.value_name)
                } else {
                    joined
                }
            }
        }
    }
}
