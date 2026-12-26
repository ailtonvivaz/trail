/// The app's executable as the unified log names it: the process name and the end of its image
/// path (`…/Name.app/Executable`), stable across relaunches and reinstalls.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ApplicationImage {
    pub bundle_directory: String,
    pub executable: String,
}

impl ApplicationImage {
    pub fn predicate(&self) -> String {
        format!(
            "process == {} AND processImagePath ENDSWITH {}",
            quoted(&self.executable),
            quoted(&format!("/{}/{}", self.bundle_directory, self.executable))
        )
    }
}

/// An NSPredicate string literal.
fn quoted(text: &str) -> String {
    format!("\"{}\"", text.replace('\\', "\\\\").replace('"', "\\\""))
}
