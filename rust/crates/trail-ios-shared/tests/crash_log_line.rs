use std::time::SystemTime;

use trail_diagnostics::{CrashKind, CrashLogSignalReader};
use trail_ios_shared::{IosLogBackfillParser, IosLogFollowLine};

/// A `log stream --style ndjson` line of an iOS 26.2 Simulator (Swift `fatalError`).
const LINE: &str = r#"{"timezoneName":"","messageType":"Default","eventType":"logEvent","source":null,"formatString":"%s","userID":503,"activityIdentifier":0,"subsystem":"","category":"","threadID":14634904,"senderImageUUID":"C62F8D53-88B1-335B-991E-5BC56D71D347","backtrace":{"frames":[{"imageOffset":103512,"imageUUID":"C62F8D53-88B1-335B-991E-5BC56D71D347"}]},"bootUUID":"","processImagePath":"\/Users\/dev\/Library\/Developer\/CoreSimulator\/Devices\/920C7471-4CFB-4CEE-8427-CE6023DDDF50\/data\/Containers\/Bundle\/Application\/667AA0FE-BAFE-444C-AAEF-C6D71EBA0061\/TrailCrashSample.app\/TrailCrashSample","senderImagePath":"\/Library\/Developer\/CoreSimulator\/Volumes\/iOS_23C52\/Library\/Developer\/CoreSimulator\/Profiles\/Runtimes\/iOS 26.2.simruntime\/Contents\/Resources\/RuntimeRoot\/usr\/lib\/swift\/libswiftCore.dylib","timestamp":"2026-11-08 21:18:12.458820-0300","machTimestamp":2695181771918,"eventMessage":"TrailCrashSample\/TrailCrashSampleApp.swift:40: Fatal error: Trail crash sample: swift fatal","processImageUUID":"5BDF94C1-448E-47F2-8494-4FF59082078D","traceID":1701553600448430084,"processID":45120,"senderProgramCounter":103512,"parentActivityIdentifier":0}"#;

#[test]
fn the_live_ndjson_line_of_a_swift_fatal_error_becomes_a_swift_fatal_signal_with_its_pid() {
    let IosLogFollowLine::Entry(entry) = IosLogBackfillParser.parse_follow_line(LINE, 64 * 1024) else {
        panic!("the line did not parse");
    };
    let signal = CrashLogSignalReader.signal(&entry, SystemTime::now()).unwrap();
    assert_eq!(signal.kind, CrashKind::SwiftFatal);
    assert_eq!(signal.pid, Some(45120));
    assert_eq!(
        signal.message.as_deref(),
        Some("TrailCrashSample/TrailCrashSampleApp.swift:40: Fatal error: Trail crash sample: swift fatal")
    );
}
