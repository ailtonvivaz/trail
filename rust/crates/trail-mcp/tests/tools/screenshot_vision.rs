//! `take_screenshot` with a vision difference and at each resolution.

use std::sync::Arc;

use async_trait::async_trait;
use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use serde_json::json;
use trail_client::TrailClientResult;
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;

use crate::tools::daemon::{Outcome, metadata, model};
use crate::tools::more_support::Session;

struct Client {
    png: Vec<u8>,
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn full_page_screenshot(
        &self,
        device_id: &str,
        request: ScrollRequest,
    ) -> TrailClientResult<FullPageScreenshot> {
        assert_eq!((device_id, request.max_swipes, request.timeout_milliseconds), ("device-a", 4, 2500));
        Ok(FullPageScreenshot {
            png: self.png.clone(),
            pages: 2,
            stop: "end".into(),
            viewport_height: 3,
            fixed_top_height: None,
            fixed_bottom_height: Some(1),
        })
    }

    async fn capture_screen_image(&self, _device_id: &str) -> TrailClientResult<ScreenCapture> {
        Ok(ScreenCapture {
            device_id: "device-a".into(),
            png: self.png.clone(),
            geometry: model(json!({
                "viewportInScreenPoints": { "x": 0, "y": 0, "width": 4, "height": 4 },
                "pixelSize": { "width": 4, "height": 4 },
                "scale": 1,
                "orientation": "portrait",
                "devicePhysicalOrientation": "portrait",
            })),
            sha256: "a".repeat(64),
            session_id: "session".into(),
            generation: 1,
            captured_at_monotonic_nanoseconds: 1,
            metadata: model(metadata()),
        })
    }
}

async fn session(png: &[u8]) -> Session {
    Session::start(Arc::new(Client { png: png.to_vec() }), Some("device-a")).await
}

fn image(result: &Outcome) -> (Vec<u8>, String) {
    let content = result.result["content"].as_array().unwrap();
    let image = content.iter().find(|item| item["type"] == "image").unwrap();
    let data = STANDARD.decode(image["data"].as_str().unwrap()).unwrap();
    (data, image["mimeType"].as_str().unwrap().to_owned())
}

/// The height and width a JPEG's frame header declares.
fn jpeg_size(jpeg: &[u8]) -> (u16, u16) {
    let mut at = 2;
    while at + 9 < jpeg.len() {
        let marker = jpeg[at + 1];
        if matches!(marker, 0xC0..=0xC2) {
            let word = |offset: usize| u16::from_be_bytes([jpeg[offset], jpeg[offset + 1]]);
            return (word(at + 5), word(at + 7));
        }
        at += 2 + usize::from(u16::from_be_bytes([jpeg[at + 2], jpeg[at + 3]]));
    }
    panic!("no JPEG frame header");
}

fn crc32(bytes: &[u8]) -> u32 {
    !bytes.iter().fold(!0_u32, |crc, byte| {
        (0..8).fold(crc ^ u32::from(*byte), |crc, _| (crc >> 1) ^ (0xEDB8_8320 & (crc & 1).wrapping_neg()))
    })
}

fn adler32(bytes: &[u8]) -> u32 {
    let (a, b) = bytes.iter().fold((1_u32, 0_u32), |(a, b), byte| {
        let a = (a + u32::from(*byte)) % 65_521;
        (a, (b + a) % 65_521)
    });
    (b << 16) | a
}

/// An 8-bit palette PNG whose pixel at a column and row is `palette[pixel]`, stored without
/// compression: one byte a pixel keeps a phone-sized frame within what a result carries.
fn png(width: u32, height: u32, palette: &[[u8; 3]], pixel: impl Fn(u32, u32) -> u8) -> Vec<u8> {
    let mut rows = Vec::new();
    for row in 0..height {
        rows.push(0); // no filter
        rows.extend((0..width).map(|column| pixel(column, row)));
    }
    let mut stream = vec![0x78, 0x01];
    let blocks: Vec<&[u8]> = rows.chunks(65_535).collect();
    for (index, block) in blocks.iter().enumerate() {
        stream.push(u8::from(index + 1 == blocks.len()));
        let length = u16::try_from(block.len()).unwrap();
        stream.extend_from_slice(&length.to_le_bytes());
        stream.extend_from_slice(&(!length).to_le_bytes());
        stream.extend_from_slice(block);
    }
    stream.extend_from_slice(&adler32(&rows).to_be_bytes());

    let mut header = [width.to_be_bytes(), height.to_be_bytes()].concat();
    header.extend_from_slice(&[8, 3, 0, 0, 0]);
    let mut file = vec![0x89, b'P', b'N', b'G', b'\r', b'\n', 0x1A, b'\n'];
    for (kind, data) in [(b"IHDR", header), (b"PLTE", palette.concat()), (b"IDAT", stream), (b"IEND", Vec::new())] {
        file.extend_from_slice(&u32::try_from(data.len()).unwrap().to_be_bytes());
        let chunk = [kind.as_slice(), &data].concat();
        file.extend_from_slice(&chunk);
        file.extend_from_slice(&crc32(&chunk).to_be_bytes());
    }
    file
}

/// A phone-like frame: a gradient background, a status bar, and rows of flat cards.
fn synthetic_screen() -> Vec<u8> {
    const GRADIENT: u8 = 38;
    let mut palette: Vec<[u8; 3]> = (0..GRADIENT).map(|step| [242 - step, 245 - step, 255 - step / 3]).collect();
    palette.extend([[26, 77, 230], [255, 255, 255], [51, 51, 64], [153, 153, 166]]);
    let [bar, card, title, caption] = [GRADIENT, GRADIENT + 1, GRADIENT + 2, GRADIENT + 3];
    png(1206, 2622, &palette, |column, row| {
        if row < 220 {
            return bar;
        }
        let index = row.saturating_sub(250) / 190;
        let within = row.saturating_sub(250) % 190;
        if row >= 250 && index < 12 && within < 150 && (60..1146).contains(&column) {
            let length = 500 + (index % 3) * 120;
            if (56..80).contains(&within) && (110..110 + length).contains(&column) {
                return title;
            }
            if (104..120).contains(&within) && (110..460).contains(&column) {
                return caption;
            }
            return card;
        }
        u8::try_from(row * u32::from(GRADIENT) / 2622).unwrap()
    })
}

fn red() -> Vec<u8> {
    png(4, 4, &[[255, 0, 0]], |_, _| 0)
}

#[tokio::test]
async fn a_full_page_screenshot_returns_the_native_png_and_scroll_result() {
    let original = red();
    let mut session = session(&original).await;
    let result = session.call("take_full_page_screenshot", json!({"maxPages":4,"timeoutMs":2500})).await;
    assert_eq!(image(&result), (original, "image/png".into()));
    assert_eq!(
        result.output(),
        &json!({
            "deviceId":"device-a","pages":2,"stop":"end","reachedEnd":true,
            "viewportHeight":3,"fixedBottomHeight":1
        })
    );
}

#[tokio::test]
async fn a_vision_screenshot_returns_the_filtered_image_and_names_the_vision() {
    let original = red();
    let mut session = session(&original).await;

    let plain = session.call("take_screenshot", json!({ "resolution": "native" })).await;
    let filtered =
        session.call("take_screenshot", json!({ "vision": "protan", "level": 10, "resolution": "native" })).await;

    assert_eq!(image(&plain).0, original);
    assert_ne!(image(&filtered).0, original);
    assert_eq!(filtered.output()["vision"], "protan");
    assert!(plain.output().get("vision").is_none());
}

#[tokio::test]
async fn the_default_image_is_a_small_jpeg_and_native_is_the_original_png() {
    let original = synthetic_screen();
    let mut session = session(&original).await;

    let reduced = session.call("take_screenshot", json!({})).await;
    let native = session.call("take_screenshot", json!({ "resolution": "native" })).await;

    let (jpeg, mime) = image(&reduced);
    assert_eq!(mime, "image/jpeg");
    assert!(jpeg.len() <= 200_000, "{}", jpeg.len());
    assert_eq!(jpeg_size(&jpeg), (1024, 471));
    let (data, mime) = image(&native);
    assert!(data == original);
    assert_eq!(mime, "image/png");
}

#[tokio::test]
async fn vision_is_applied_to_the_full_frame_before_it_is_reduced() {
    let mut session = session(&synthetic_screen()).await;

    let plain = image(&session.call("take_screenshot", json!({})).await);
    let grayscale = image(&session.call("take_screenshot", json!({ "vision": "grayscale" })).await);

    assert!(plain.0 != grayscale.0);
    assert_eq!(grayscale.1, "image/jpeg");
    assert_eq!(jpeg_size(&grayscale.0).0, 1024);
}

#[tokio::test]
async fn an_unknown_resolution_is_rejected() {
    let mut session = session(&red()).await;
    assert!(session.call("take_screenshot", json!({ "resolution": "huge" })).await.is_error());
}

#[tokio::test]
async fn level_without_vision_and_out_of_range_levels_fail_before_capture() {
    let mut session = session(&red()).await;
    for arguments in [json!({ "level": 3 }), json!({ "vision": "deutan", "level": 11 })] {
        session.call("take_screenshot", arguments).await.refusal();
    }
}
