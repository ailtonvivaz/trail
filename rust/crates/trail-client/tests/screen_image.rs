use image::{ImageFormat, Rgba, RgbaImage};
use trail_client::{
    LinearRgbMatrix3x3, ScreenImageFormat, VisualAccessibilityEffect as Effect, VisualAccessibilityLevel as Level,
    VisualAccessibilityMode as Mode, VisualAccessibilitySimulation as Simulation, reduced,
};

fn matrix(mode: Mode, level: Level) -> LinearRgbMatrix3x3 {
    match Simulation::with_level(mode, Some(level)).resolved_effect() {
        Effect::ColorMatrix(matrix) => matrix,
        effect => panic!("expected a color matrix, got {effect:?}"),
    }
}

fn png(width: u32, height: u32, color: [u8; 4]) -> Vec<u8> {
    let mut bytes = std::io::Cursor::new(Vec::new());
    RgbaImage::from_pixel(width, height, Rgba(color)).write_to(&mut bytes, ImageFormat::Png).unwrap();
    bytes.into_inner()
}

fn center(data: &[u8]) -> (u32, u32, [u8; 4]) {
    let image = image::load_from_memory(data).unwrap().to_rgba8();
    let (width, height) = image.dimensions();
    (width, height, image.get_pixel(width / 2, height / 2).0)
}

#[test]
fn modes_keep_their_order() {
    let names: Vec<&str> = Mode::ALL.iter().map(|mode| mode.as_str()).collect();
    assert_eq!(names, ["normal", "blurred", "protan", "deutan", "tritan", "grayscale"]);
}

#[test]
fn levels_accept_exactly_zero_through_ten() {
    assert_eq!(Level::new(-1), None);
    assert_eq!(Level::new(0), Some(Level::ZERO));
    assert_eq!(Level::new(10), Some(Level::TEN));
    assert_eq!(Level::new(11), None);
}

#[test]
fn normal_and_zero_strength_have_no_effect() {
    assert_eq!(Simulation::new(Mode::Normal).resolved_effect(), Effect::None);
    assert_eq!(Simulation::with_level(Mode::Blurred, Some(Level::ZERO)).resolved_effect(), Effect::None);
    assert_eq!(Simulation::with_level(Mode::Protan, Some(Level::ZERO)).resolved_effect(), Effect::None);
}

#[test]
fn blur_intensity_maps_linearly() {
    for (level, standard_deviation) in [(Level::FIVE, 2.5), (Level::TEN, 5.0)] {
        assert_eq!(
            Simulation::with_level(Mode::Blurred, Some(level)).resolved_effect(),
            Effect::GaussianBlur { standard_deviation }
        );
    }
}

#[test]
fn matrices_match_the_reference_vectors() {
    let sample = [0.25, 0.5, 0.75];
    let goldens = [
        (Mode::Grayscale, Level::TEN, [0.4649, 0.4649, 0.4649]),
        (Mode::Protan, Level::FIVE, [0.3510735, 0.49202925, 0.75794875]),
        (Mode::Protan, Level::TEN, [0.410712, 0.49617825, 0.76397]),
        (Mode::Deutan, Level::FIVE, [0.32431175, 0.4637185, 0.748387]),
        (Mode::Deutan, Level::TEN, [0.3511775, 0.4418315, 0.74517575]),
        (Mode::Tritan, Level::FIVE, [0.23460425, 0.51343675, 0.6846335]),
        (Mode::Tritan, Level::TEN, [0.14142325, 0.55650325, 0.57479175]),
    ];
    for (mode, level, expected) in goldens {
        let actual = matrix(mode, level).applying(sample);
        for (actual, expected) in actual.into_iter().zip(expected) {
            assert!((actual - expected).abs() < 1e-8, "{mode:?} {level:?}: {actual} != {expected}");
        }
    }
}

#[test]
fn no_effect_returns_the_screenshot_untouched() {
    let source = png(4, 4, [255, 0, 0, 255]);
    assert_eq!(Effect::None.applying_to_png(&source, 1.0).unwrap(), source);
}

#[test]
fn protanopia_shifts_pure_red_and_keeps_the_size() {
    let effect = Simulation::with_level(Mode::Protan, Some(Level::TEN)).resolved_effect();
    let (width, height, [red, green, ..]) = center(&effect.applying_to_png(&png(4, 4, [255, 0, 0, 255]), 1.0).unwrap());
    assert_eq!((width, height), (4, 4));
    assert!(red < 200 && green > 40, "{red} {green}");
}

#[test]
fn blur_keeps_an_opaque_image_of_the_same_size() {
    let effect = Simulation::with_level(Mode::Blurred, Some(Level::TEN)).resolved_effect();
    let (width, height, [_, _, blue, alpha]) =
        center(&effect.applying_to_png(&png(4, 4, [0, 0, 255, 255]), 3.0).unwrap());
    assert_eq!((width, height, alpha), (4, 4, 255));
    assert!(blue > 250, "{blue}");
}

#[test]
fn reducing_limits_the_longest_side_and_never_enlarges() {
    let large = reduced(&png(1200, 2400, [0, 255, 0, 255]), 1024, ScreenImageFormat::Jpeg, 0.75).unwrap();
    let (width, height, _) = center(&large);
    assert_eq!((width, height), (512, 1024));
    let small = reduced(&png(10, 20, [0, 255, 0, 255]), 1024, ScreenImageFormat::Png, 0.75).unwrap();
    let (width, height, _) = center(&small);
    assert_eq!((width, height), (10, 20));
    assert!(reduced(b"not a png", 1024, ScreenImageFormat::Png, 0.75).is_err());
}
