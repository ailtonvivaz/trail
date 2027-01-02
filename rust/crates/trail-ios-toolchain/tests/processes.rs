//! The host's process listings, read on this Mac.
#![cfg(target_os = "macos")]

use std::process::{Command, Stdio};

use trail_ios_toolchain::native::{all_process_ids, child_process_ids};

#[test]
fn the_children_of_a_process_are_the_ones_it_started() {
    let parent = i32::try_from(std::process::id()).unwrap();
    let mut child = Command::new("/bin/cat").stdin(Stdio::piped()).stdout(Stdio::null()).spawn().unwrap();
    let pid = i32::try_from(child.id()).unwrap();

    let children = child_process_ids(parent).unwrap();
    drop(child.stdin.take());
    child.wait().unwrap();

    assert!(children.contains(&pid));
    assert!(!children.contains(&parent));
    assert!(child_process_ids(pid).unwrap().is_empty(), "a process that is gone has no children");
    assert!(all_process_ids().unwrap().contains(&parent));
}
