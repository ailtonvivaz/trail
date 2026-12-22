use std::error::Error;
use std::fmt;

use serde::{Deserialize, Serialize};

/// Where a node starts in the source, 1-based (columns count Unicode scalars).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct ScenarioSourcePosition {
    pub line: usize,
    pub column: usize,
}

impl ScenarioSourcePosition {
    pub fn new(line: usize, column: usize) -> Self {
        Self { line, column }
    }
}

impl fmt::Display for ScenarioSourcePosition {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "{}:{}", self.line, self.column)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ScenarioDiagnosticCode {
    /// The text is not YAML (or JSON).
    Syntax,
    DuplicateKey,
    UnknownKey,
    UnknownTool,
    MissingTool,
    MultipleTools,
    MissingKey,
    /// Wrong type, or a value the runtime refuses.
    InvalidValue,
    UndeclaredVariable,
    /// The file crosses one of `ScenarioLimits`; `limit` says which.
    TooLarge,
}

impl ScenarioDiagnosticCode {
    pub const ALL: [Self; 10] = [
        Self::Syntax,
        Self::DuplicateKey,
        Self::UnknownKey,
        Self::UnknownTool,
        Self::MissingTool,
        Self::MultipleTools,
        Self::MissingKey,
        Self::InvalidValue,
        Self::UndeclaredVariable,
        Self::TooLarge,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Syntax => "syntax",
            Self::DuplicateKey => "duplicateKey",
            Self::UnknownKey => "unknownKey",
            Self::UnknownTool => "unknownTool",
            Self::MissingTool => "missingTool",
            Self::MultipleTools => "multipleTools",
            Self::MissingKey => "missingKey",
            Self::InvalidValue => "invalidValue",
            Self::UndeclaredVariable => "undeclaredVariable",
            Self::TooLarge => "tooLarge",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|code| code.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ScenarioDiagnosticLimitKind {
    /// The file's text, in UTF-8 bytes.
    FileSize,
    /// Collections nested in one another.
    Nesting,
    /// `*` characters that could start an alias.
    Aliases,
    /// One text value, in UTF-8 bytes.
    Text,
    /// Nodes read, counting each repeated value every time.
    Nodes,
    Steps,
    Variables,
}

impl ScenarioDiagnosticLimitKind {
    pub const ALL: [Self; 7] =
        [Self::FileSize, Self::Nesting, Self::Aliases, Self::Text, Self::Nodes, Self::Steps, Self::Variables];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::FileSize => "fileSize",
            Self::Nesting => "nesting",
            Self::Aliases => "aliases",
            Self::Text => "text",
            Self::Nodes => "nodes",
            Self::Steps => "steps",
            Self::Variables => "variables",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|kind| kind.as_str() == raw)
    }
}

/// The limit a `tooLarge` file crosses.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ScenarioDiagnosticLimit {
    pub kind: ScenarioDiagnosticLimitKind,
    pub maximum: usize,
}

impl ScenarioDiagnosticLimit {
    pub fn new(kind: ScenarioDiagnosticLimitKind, maximum: usize) -> Self {
        Self { kind, maximum }
    }
}

/// One problem in a Scenario file, at the node that has it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ScenarioDiagnostic {
    pub position: ScenarioSourcePosition,
    /// Where in the document: `steps[3].tap.query`.
    pub path: String,
    pub code: ScenarioDiagnosticCode,
    pub message: String,
    /// Set exactly when `code` is `TooLarge`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<ScenarioDiagnosticLimit>,
}

impl ScenarioDiagnostic {
    pub fn new(
        position: ScenarioSourcePosition,
        path: impl Into<String>,
        code: ScenarioDiagnosticCode,
        message: impl Into<String>,
    ) -> Self {
        Self { position, path: path.into(), code, message: message.into(), limit: None }
    }

    /// A file that crosses `limit`.
    pub fn too_large(
        position: ScenarioSourcePosition,
        path: impl Into<String>,
        limit: ScenarioDiagnosticLimit,
        message: impl Into<String>,
    ) -> Self {
        Self { limit: Some(limit), ..Self::new(position, path, ScenarioDiagnosticCode::TooLarge, message) }
    }

    /// The compiler form editors and terminals link: `file:line:column: message`.
    pub fn formatted(&self, file_name: &str) -> String {
        format!("{file_name}:{}: {}", self.position, self.message)
    }
}

/// `line:column: message`.
impl fmt::Display for ScenarioDiagnostic {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "{}: {}", self.position, self.message)
    }
}

/// A file that cannot become a Scenario. Holds every semantic problem at once; a syntax error
/// stops at itself, since nothing after it can be trusted.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ScenarioValidationFailure {
    pub diagnostics: Vec<ScenarioDiagnostic>,
}

impl ScenarioValidationFailure {
    pub fn new(mut diagnostics: Vec<ScenarioDiagnostic>) -> Self {
        diagnostics.sort_by_key(|diagnostic| diagnostic.position);
        Self { diagnostics }
    }
}

impl fmt::Display for ScenarioValidationFailure {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        let lines: Vec<String> = self.diagnostics.iter().map(ToString::to_string).collect();
        formatter.write_str(&lines.join("\n"))
    }
}

impl Error for ScenarioValidationFailure {}
