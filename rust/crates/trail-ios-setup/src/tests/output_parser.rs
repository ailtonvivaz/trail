//! Lines captured from a real `xcodebuild -downloadPlatform iOS -buildVersion 24C5049d` on a pt-BR
//! Mac, plus the en-locale form of the same lines.

use trail_device::{PlatformSetupFailureClass, PlatformSetupPhase, PlatformSetupProgress};

use crate::download_output_parser::{XcodeDownloadLineEvent, XcodeDownloadOutputParser, classify_download_failure};

const PREFIX: &str = "Downloading iOS 27.3 Simulator (24C5049d) (arm64): ";

fn parse(line: &str) -> Option<XcodeDownloadLineEvent> {
    XcodeDownloadOutputParser { expected_total_bytes: Some(8_990_000_000) }.parse(line)
}

fn status(text: &str) -> Option<XcodeDownloadLineEvent> {
    parse(&format!("{PREFIX}{text}"))
}

fn downloading(done: i64) -> Option<XcodeDownloadLineEvent> {
    let mut progress = PlatformSetupProgress::new(PlatformSetupPhase::Downloading);
    progress.bytes_done = Some(done);
    progress.bytes_total = Some(8_990_000_000);
    Some(XcodeDownloadLineEvent::Progress(progress))
}

#[test]
fn a_progress_line_with_byte_counts_in_either_locale() {
    assert_eq!(status("70,6% (6,35 GB of 8,99 GB)"), downloading(6_350_000_000));
    assert_eq!(status("70.6% (6.35 GB of 8.99 GB)"), downloading(6_350_000_000));
    assert_eq!(status("0,0% (66 kB of 8,99 GB)"), downloading(66_000));
}

#[test]
fn a_bare_percentage_scales_the_expected_total() {
    assert_eq!(status("50,0%"), downloading(4_495_000_000));
}

#[test]
fn finding_preparing_installing_done_and_the_installed_line() {
    let phase = |phase| Some(XcodeDownloadLineEvent::Progress(PlatformSetupProgress::new(phase)));
    let preparing = phase(PlatformSetupPhase::Preparing);
    assert_eq!(parse("Finding content..."), preparing);
    assert_eq!(parse(PREFIX), preparing);
    assert_eq!(status("Preparing to download..."), preparing);
    assert_eq!(status("Installing...             "), phase(PlatformSetupPhase::Installing));
    assert_eq!(status("Done.        "), Some(XcodeDownloadLineEvent::Finished));
    assert_eq!(
        parse("iOS 27.3 (24C5049d) - 03AD849E-1418-4E11-A481-6B30D5E90CF5"),
        Some(XcodeDownloadLineEvent::Finished)
    );
}

#[test]
fn duplicate_means_already_installed() {
    assert_eq!(parse("Error: Duplicate of iOS 27.2 Simulator Runtime"), Some(XcodeDownloadLineEvent::AlreadyInstalled));
}

#[test]
fn unknown_and_empty_lines_are_ignored() {
    for line in ["", "   ", "xcodebuild: note: something else", "((("] {
        assert_eq!(parse(line), None);
    }
}

#[test]
fn known_failures_map_to_their_class() {
    use PlatformSetupFailureClass as Class;
    let cases = [
        (70, "NSURLErrorDomain Code=-1001 The request timed out.", Class::Timeout),
        (70, "Error Domain=DVTDownloadableErrorDomain Code=41 \"Unable to download\"", Class::Server),
        (70, "Error Domain=DVTDownloadableErrorDomain Code=49 \"x\"", Class::Server),
        (1, "server returned HTTP 503", Class::Server),
        (1, "The Internet connection appears to be offline. (-1009)", Class::Network),
        (1, "The network connection was lost.", Class::Network),
        (1, "NSURLErrorDomain Code=-1005", Class::Network),
        (1, "No space left on device", Class::Disk),
        (1, "There is not enough space to install", Class::Disk),
        (127, "", Class::Tool),
        (70, "something weird", Class::Unknown),
    ];
    for (exit, stderr, expected) in cases {
        assert_eq!(classify_download_failure(Some(exit), stderr, false), expected, "{stderr}");
    }
}

#[test]
fn a_missing_tool_wins() {
    assert_eq!(classify_download_failure(None, "", true), PlatformSetupFailureClass::Tool);
}
