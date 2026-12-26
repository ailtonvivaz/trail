//! The remote commands that read an application's data folder, run as the application (`run-as`).
//!
//! `adb shell` rebuilds its remote command from argv without keeping the argument boundaries, so
//! each command is one adb argument with the nested script quoted. Every script opens what it reads
//! first and checks where the open file really is, so a link never leads out of the container.

use trail_android::AndroidShell;
use trail_diagnostics::AppDataLimits;

pub(super) const ALLOWED_DIRECTORIES: [&str; 3] = ["shared_prefs", "databases", "files/mmkv"];

pub(super) const DISCOVERY_SEPARATOR: &str = "===TRAIL===";

pub(super) fn is_allowed_file(relative_path: &str) -> bool {
    ALLOWED_DIRECTORIES
        .iter()
        .any(|directory| relative_path.strip_prefix(directory).is_some_and(|rest| rest.starts_with('/')))
}

pub(super) fn run_as(application_id: &str, script: &str, arguments: &[&str]) -> String {
    let mut words = vec![
        "run-as".to_owned(),
        AndroidShell::quote(application_id),
        "sh".to_owned(),
        "-c".to_owned(),
        AndroidShell::quote(script),
    ];
    words.extend(arguments.iter().map(|argument| AndroidShell::quote(argument)));
    words.join(" ")
}

pub(super) fn read_file_command(application_id: &str, relative_path: &str) -> String {
    run_as(application_id, &canonical_file_script("exec cat <&3"), &["trail-app-data-read", relative_path])
}

pub(super) fn file_exists_command(application_id: &str, relative_path: &str) -> String {
    run_as(application_id, &file_exists_script(), &["trail-app-data-exists", relative_path])
}

pub(super) fn file_exists_script() -> String {
    [
        r"trail_root=$(pwd -P) || exit 70",
        r"trail_shell_pid=$$",
        r#"trail_open() { exec 3< "$1"; }"#,
        r#"if ! trail_open "$1" 2>/dev/null; then printf "missing\n"; exit 0; fi"#,
        r"trail_fd=/proc/$trail_shell_pid/fd/3",
        r#"[ -e "$trail_fd" ] || trail_fd=/dev/fd/3"#,
        r#"trail_target=$(realpath -- "$trail_fd") || exit 70"#,
        r#"case "$trail_target" in "$trail_root"/shared_prefs/*|"$trail_root"/databases/*|"$trail_root"/files/mmkv/*) ;; *) printf "outside\n"; exit 0 ;; esac"#,
        r#"if [ -f "$trail_fd" ]; then printf "present\n"; else printf "missing\n"; fi"#,
    ]
    .join("; ")
}

pub(super) fn list_directory_command(application_id: &str, relative_directory: &str) -> String {
    let list = format!(r#"ls -1 -- "$trail_fd/" | head -n {}"#, AppDataLimits::MAXIMUM_SOURCES + 1);
    let script = [
        r"set -e",
        r"trail_root=$(pwd -P)",
        r"trail_shell_pid=$$",
        r"trail_relative=$1",
        r#"case "$trail_relative" in shared_prefs|databases|files/mmkv) ;; *) exit 73 ;; esac"#,
        r#"exec 3< "$trail_relative""#,
        r"trail_fd=/proc/$trail_shell_pid/fd/3",
        r#"[ -e "$trail_fd" ] || trail_fd=/dev/fd/3"#,
        r#"trail_target=$(realpath -- "$trail_fd")"#,
        r#"[ "$trail_target" = "$trail_root/$trail_relative" ]"#,
        r#"[ -d "$trail_fd" ]"#,
        &list,
    ]
    .join("; ");
    run_as(application_id, &script, &["trail-app-data-list", relative_directory])
}

pub(super) fn discovery_command(application_id: &str) -> String {
    let list = format!(
        r#"trail_list() {{ trail_relative=$1; exec 3< "$trail_relative" 2>/dev/null || return 0; trail_fd=/proc/$trail_shell_pid/fd/3; [ -e "$trail_fd" ] || trail_fd=/dev/fd/3; trail_target=$(realpath -- "$trail_fd" 2>/dev/null) || return 0; [ "$trail_target" = "$trail_root/$trail_relative" ] || return 0; [ -d "$trail_fd" ] || return 0; ls -1 -- "$trail_fd/" 2>/dev/null | head -n {}; }}"#,
        AppDataLimits::MAXIMUM_SOURCES + 1
    );
    let separator = format!("echo {DISCOVERY_SEPARATOR}");
    let script = [
        "trail_root=$(pwd -P)",
        "trail_shell_pid=$$",
        &list,
        "trail_list shared_prefs",
        &separator,
        "trail_list databases",
        &separator,
        "trail_list files/mmkv",
        "true",
    ]
    .join("; ");
    run_as(application_id, &script, &[])
}

pub(super) fn canonical_file_script(final_command: &str) -> String {
    [
        r"set -e",
        r"trail_root=$(pwd -P)",
        r"trail_shell_pid=$$",
        r#"exec 3< "$1""#,
        r"trail_fd=/proc/$trail_shell_pid/fd/3",
        r#"[ -e "$trail_fd" ] || trail_fd=/dev/fd/3"#,
        r#"trail_target=$(realpath -- "$trail_fd")"#,
        r#"case "$trail_target" in "$trail_root"/shared_prefs/*|"$trail_root"/databases/*|"$trail_root"/files/mmkv/*) ;; *) exit 73 ;; esac"#,
        r#"[ -f "$trail_fd" ]"#,
        final_command,
    ]
    .join("; ")
}
