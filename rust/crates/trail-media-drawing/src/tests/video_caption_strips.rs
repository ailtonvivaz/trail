//! The screen reader's captions drawn on a video's picture: when each shows, where the strip sits,
//! and that every path (a picture in place, the raw screen's renderer) draws it.

use super::video_caption_parts::ACCOUNT;
#[cfg(target_os = "macos")]
use crate::native::test_support;
use crate::native::{Bitmap, Color};
use crate::video_caption_strips::{BOTTOM_SHARE, WIDTH_SHARE, strip};
use crate::{CGPoint, CGRect, CGSize, Picture, PlainFrameRenderer, ScreenSource, VideoCaption, VideoCaptionStrips};

fn captions() -> [VideoCaption; 2] {
    [VideoCaption::new("Mapas, Widget", 1.0, 2.0), VideoCaption::new("Calendário", 2.5, 4.0)]
}

fn size(width: f64, height: f64) -> CGSize {
    CGSize { width, height }
}

fn strips(canvas: CGSize) -> VideoCaptionStrips {
    VideoCaptionStrips::new(&captions(), canvas).expect("strips")
}

#[test]
fn a_caption_shows_from_its_start_to_its_end() {
    let strips = strips(size(400.0, 800.0));
    assert_eq!(strips.caption_at(0.5), None);
    assert_eq!(strips.caption_at(1.0), Some(0));
    assert_eq!(strips.caption_at(1.99), Some(0));
    assert_eq!(strips.caption_at(2.0), None);
    assert_eq!(strips.caption_at(3.0), Some(1));
    assert_eq!(strips.caption_at(4.0), None);
    assert_eq!(strips.changes(), [1.0, 2.0, 2.5, 4.0]);
}

#[test]
fn nothing_to_draw_without_captions_or_with_only_empty_ones() {
    assert!(VideoCaptionStrips::new(&[], size(400.0, 800.0)).is_none());
    assert!(VideoCaptionStrips::new(&[VideoCaption::new("  ", 0.0, 1.0)], size(400.0, 800.0)).is_none());
}

#[test]
fn the_strip_sits_centered_at_the_bottom_inside_the_canvas() {
    let canvas = size(1_206.0, 2_622.0);
    let strip = strips(canvas).strip(1.5).expect("strip");
    let middle = strip.frame.origin.x + strip.frame.size.width / 2.0;
    assert!((middle - canvas.width / 2.0).abs() <= 1.0);
    assert!((strip.frame.origin.y - canvas.height * BOTTOM_SHARE).abs() <= 1.0);
    assert!(strip.frame.size.width <= canvas.width * WIDTH_SHARE + 1.0);
    assert!(strip.frame.size.height < canvas.height / 4.0);
}

#[test]
fn a_caption_that_does_not_fit_is_drawn_in_several_with_no_gap() {
    let canvas = size(1_206.0, 2_622.0);
    let strips = VideoCaptionStrips::new(&[VideoCaption::new(ACCOUNT, 1.0, 9.0)], canvas).expect("strips");
    assert!(strips.captions().len() > 1);
    assert_eq!(strips.changes().len(), strips.captions().len() + 1);
    let two_lines = strip("Um\nDois", canvas).expect("strip").frame.size.height;
    for caption in strips.captions() {
        let strip = strips.strip(caption.start).expect("strip");
        assert!(strip.frame.size.height <= two_lines);
        assert!(strip.frame.size.width <= canvas.width * WIDTH_SHARE + 1.0);
    }
}

#[cfg(target_os = "macos")]
#[test]
fn drawn_on_a_picture_in_place_only_under_the_caption() {
    let canvas = size(200.0, 400.0);
    let strips = strips(canvas);
    let strip = strips.strip(1.5).expect("strip");
    let during = test_support::white_buffer(200, 400).expect("buffer");
    strips.draw_on_buffer(1.5, &during);
    // CoreVideo rows run from the top; the strip's frame is y up. In the strip's side padding,
    // halfway up: never under a letter or a rounded corner.
    let x = strip.frame.origin.x as usize + 3;
    let y = (canvas.height - (strip.frame.origin.y + strip.frame.size.height / 2.0)) as usize;
    assert!(test_support::green(&during, x, y).is_some_and(|green| green < 100));
    assert_eq!(test_support::green(&during, 100, 20), Some(255));
    let between = test_support::white_buffer(200, 400).expect("buffer");
    strips.draw_on_buffer(2.2, &between);
    assert_eq!(test_support::green(&between, x, y), Some(255));
}

fn white(width: usize, height: usize) -> Picture {
    let bitmap = Bitmap::rgba(width, height).expect("bitmap");
    bitmap.set_fill(&Color::srgb(1.0, 1.0, 1.0, 1.0));
    bitmap.fill_rect(CGRect { origin: CGPoint { x: 0.0, y: 0.0 }, size: size(width as f64, height as f64) });
    bitmap.picture().expect("picture")
}

/// The green of `picture` at a point with y up.
fn green(picture: &Picture, x: f64, y: f64) -> u8 {
    let pixels = picture.rgba().expect("pixels");
    pixels.get_pixel(x as u32, pixels.height() - 1 - y as u32)[1]
}

#[test]
fn the_raw_screen_renderer_draws_the_captions_over_the_screen() {
    let canvas = size(200.0, 400.0);
    let renderer = PlainFrameRenderer::new(strips(canvas));
    let strip = renderer.captions().strip(1.5).expect("strip");
    let screen = white(200, 400);
    let x = strip.frame.origin.x + 3.0;
    let y = strip.frame.origin.y + strip.frame.size.height / 2.0;
    let at = |t: u64| renderer.picture(Some(ScreenSource::Image(&screen)), t).expect("picture");
    assert!(green(&at(1_500_000_000), x, y) < 100);
    assert_eq!(green(&at(2_200_000_000), x, y), 255);
    assert_eq!(renderer.canvas(), canvas);
}

#[test]
fn a_stretch_in_the_other_orientation_is_shown_whole_letterboxed() {
    let renderer = PlainFrameRenderer::new(strips(size(200.0, 400.0)));
    // A 400 × 200 landscape screen fits as 200 × 100, 150 from the bottom.
    let screen = white(400, 200);
    let picture = renderer.picture(Some(ScreenSource::Image(&screen)), 2_200_000_000).expect("picture");
    assert_eq!((picture.width(), picture.height()), (200, 400));
    assert_eq!(green(&picture, 5.0, 200.0), 255);
    assert_eq!(green(&picture, 195.0, 200.0), 255);
    assert_eq!(green(&picture, 100.0, 100.0), 0);
    assert_eq!(green(&picture, 100.0, 300.0), 0);
}
