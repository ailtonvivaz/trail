//! What Trail calls the computer it runs on, in the texts people and agents read.

/// `this Mac` or `this computer`, as a literal for `concat!`.
#[cfg(target_os = "macos")]
#[macro_export]
macro_rules! this_host {
    () => {
        "this Mac"
    };
}

/// `this Mac` or `this computer`, as a literal for `concat!`.
#[cfg(not(target_os = "macos"))]
#[macro_export]
macro_rules! this_host {
    () => {
        "this computer"
    };
}

/// The same words, for a format string.
pub const THIS_HOST: &str = this_host!();

/// `the Mac` or `the computer`, as a literal for `concat!`.
#[cfg(target_os = "macos")]
#[macro_export]
macro_rules! the_host {
    () => {
        "the Mac"
    };
}

/// `the Mac` or `the computer`, as a literal for `concat!`.
#[cfg(not(target_os = "macos"))]
#[macro_export]
macro_rules! the_host {
    () => {
        "the computer"
    };
}

/// The same words, for a format string.
pub const THE_HOST: &str = the_host!();

/// `Mac` or `Computer`, to begin a label.
pub const HOST_LABEL: &str = if cfg!(target_os = "macos") { "Mac" } else { "Computer" };
