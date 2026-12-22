//! Which files the client reads as the small UTF-8 texts it hands to the daemon.

use std::path::{Path, PathBuf};

use tempfile::TempDir;
use trail_client::TrailTextFile;

fn temporary_file(data: &[u8]) -> (TempDir, PathBuf) {
    let directory = tempfile::tempdir().unwrap();
    let file = directory.path().join("file.trail");
    std::fs::write(&file, data).unwrap();
    (directory, file)
}

fn failure(file: &Path) -> Option<String> {
    TrailTextFile::read(file, "file.trail").err()
}

#[test]
fn a_small_utf_8_file_reads_back_as_text() {
    let (_directory, file) = temporary_file("name: pão\n".as_bytes());
    assert_eq!(TrailTextFile::read(&file, "file.trail"), Ok("name: pão\n".to_owned()));
}

#[test]
fn invalid_utf_8_names_the_line_and_column_of_the_first_bad_byte() {
    let mut data = "name: S\napp: ã".as_bytes().to_vec();
    data.push(0xFF);
    let (_directory, file) = temporary_file(&data);
    assert_eq!(failure(&file).as_deref(), Some("file.trail:2:7: The file is not valid UTF-8 text."));
}

#[test]
fn a_directory_a_missing_file_and_an_empty_path_are_refused_with_a_message() {
    let (directory, _file) = temporary_file(b"");
    assert_eq!(failure(directory.path()).as_deref(), Some("file.trail is not a regular file."));
    assert!(failure(&directory.path().join("missing.trail")).is_some());
    assert_eq!(TrailTextFile::read(Path::new(""), ""), Err("The file path is empty.".to_owned()));
}

#[test]
fn a_file_over_the_limit_is_refused_before_it_is_read() {
    let size = usize::try_from(TrailTextFile::MAXIMUM_BYTES).unwrap() + 1;
    let (_directory, file) = temporary_file(&vec![0; size]);
    let expected = format!("file.trail is {size} bytes; the limit is {} bytes.", TrailTextFile::MAXIMUM_BYTES);
    assert_eq!(failure(&file), Some(expected));
}

#[cfg(unix)]
#[test]
fn a_symlink_reads_as_the_file_it_points_to() {
    let (directory, file) = temporary_file(b"name: S\n");
    let link = directory.path().join("link.trail");
    std::os::unix::fs::symlink(&file, &link).unwrap();
    assert_eq!(TrailTextFile::read(&link, "link.trail"), Ok("name: S\n".to_owned()));
}
