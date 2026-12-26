use trail_client::{PhysicalDevicePairingQRCode as Code, PhysicalDevicePairingQRCodeFailure as Failure};

const PAYLOAD: &str = "WIFI:T:ADB;S:trail-1a2b3c4d;P:9f8e7d6c5b4a;;";
const START: &str = "\u{1B}[38;5;16;48;5;231m";
const RESET: &str = "\u{1B}[0m";

#[test]
fn the_payload_becomes_a_square_matrix_with_the_finder_patterns_in_three_corners() {
    let code = Code::new(PAYLOAD).unwrap();
    let side = code.modules.len();
    assert!(side >= 21 && (side - 21).is_multiple_of(4));
    assert!(code.modules.iter().all(|row| row.len() == side));
    // A finder pattern is a 7x7 ring around a 3x3 block: dark all along its edge.
    for (row, column) in [(0, 0), (0, side - 7), (side - 7, 0)] {
        for offset in 0..7 {
            assert!(code.modules[row][column + offset]);
            assert!(code.modules[row + 6][column + offset]);
            assert!(code.modules[row + offset][column]);
            assert!(code.modules[row + offset][column + 6]);
        }
        assert!(code.modules[row + 3][column + 3]);
    }
}

#[test]
fn an_empty_payload_is_refused() {
    assert_eq!(Code::new(""), Err(Failure::EmptyPayload));
}

#[test]
fn the_terminal_drawing_is_black_on_white_with_two_module_rows_per_line() {
    let code = Code::new(PAYLOAD).unwrap();
    let lines = code.terminal_lines();
    let width = code.modules.len() + Code::QUIET_ZONE * 2;
    assert_eq!(lines.len(), width.div_ceil(2));
    assert!(lines.iter().all(|line| line.starts_with(START) && line.ends_with(RESET)));
    let drawn: Vec<&str> = lines.iter().map(|line| &line[START.len()..line.len() - RESET.len()]).collect();
    assert!(drawn.iter().all(|line| line.chars().count() == width));
    assert!(drawn[0].chars().all(|block| block == ' '), "the first line is quiet zone");
}

#[test]
fn the_png_is_sized_by_the_scale_and_the_quiet_zone_and_the_text_is_never_printed() {
    let code = Code::new(PAYLOAD).unwrap();
    let data = code.png_data(4).unwrap();
    assert_eq!(data[..8], [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
    // IHDR: width and height, big endian, at bytes 16 to 23.
    let number = |bytes: &[u8]| bytes.iter().fold(0usize, |value, byte| (value << 8) | usize::from(*byte));
    let side = (code.modules.len() + 8) * 4;
    assert_eq!((number(&data[16..20]), number(&data[20..24])), (side, side));
    let printed = format!("{code} {code:?}");
    assert!(!printed.contains("9f8e7d6c5b4a") && !printed.contains("trail-1a2b3c4d"));
}
