//! The QR code of a pairing (`PhysicalDevicePairingTicket.qrPayload`) as a module matrix, drawn for
//! a terminal or encoded as a PNG. One renderer for the CLI and the MCP, so both show the same
//! code. The payload is a secret: the type keeps only the modules, never prints or encodes the text
//! it came from, and every caller draws it without logging it.

use std::fmt;

use image::codecs::png::PngEncoder;
use image::{GrayImage, Luma};
use qrcode::{Color, EcLevel, QrCode};

/// Why a payload could not become a code.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PhysicalDevicePairingQRCodeFailure {
    EmptyPayload,
    GenerationFailed,
}

#[derive(Clone, PartialEq, Eq)]
pub struct PhysicalDevicePairingQRCode {
    /// Square matrix, `true` for a dark module, row 0 on top. No quiet zone.
    pub modules: Vec<Vec<bool>>,
}

impl PhysicalDevicePairingQRCode {
    /// Quiet zone every QR needs around it in a terminal, in modules.
    pub const QUIET_ZONE: usize = 2;

    pub fn new(payload: &str) -> Result<Self, PhysicalDevicePairingQRCodeFailure> {
        if payload.is_empty() {
            return Err(PhysicalDevicePairingQRCodeFailure::EmptyPayload);
        }
        // Medium correction: a phone camera reads it at arm's length and the code stays small.
        let code = QrCode::with_error_correction_level(payload.as_bytes(), EcLevel::M)
            .map_err(|_| PhysicalDevicePairingQRCodeFailure::GenerationFailed)?;
        let modules = code
            .to_colors()
            .chunks(code.width())
            .map(|row| row.iter().map(|color| *color == Color::Dark).collect())
            .collect();
        Ok(Self { modules })
    }

    /// The code as terminal lines: two module rows per text line (half blocks), black on white
    /// whatever the terminal's theme, with a quiet zone. The lines carry ANSI colors, so draw them
    /// only on a terminal.
    pub fn terminal_lines(&self) -> Vec<String> {
        const START: &str = "\u{1B}[38;5;16;48;5;231m";
        const RESET: &str = "\u{1B}[0m";
        let margin = Self::QUIET_ZONE;
        let side = self.modules.len() + margin * 2;
        let dark = |row: usize, column: usize| {
            let (Some(row), Some(column)) = (row.checked_sub(margin), column.checked_sub(margin)) else {
                return false;
            };
            self.modules.get(row).and_then(|line| line.get(column)).copied().unwrap_or(false)
        };
        (0..side)
            .step_by(2)
            .map(|row| {
                let blocks: String = (0..side)
                    .map(|column| match (dark(row, column), dark(row + 1, column)) {
                        (true, true) => '█',
                        (true, false) => '▀',
                        (false, true) => '▄',
                        (false, false) => ' ',
                    })
                    .collect();
                format!("{START}{blocks}{RESET}")
            })
            .collect()
    }

    /// The code as a black-on-white PNG, `scale` pixels per module, with a four-module quiet zone.
    pub fn png_data(&self, scale: u32) -> Result<Vec<u8>, PhysicalDevicePairingQRCodeFailure> {
        const MARGIN: u32 = 4;
        let failed = PhysicalDevicePairingQRCodeFailure::GenerationFailed;
        let scale = scale.max(1);
        let modules = u32::try_from(self.modules.len()).map_err(|_| failed)?;
        let side = (modules + MARGIN * 2).checked_mul(scale).ok_or(failed)?;
        let image = GrayImage::from_fn(side, side, |x, y| {
            let module = |pixel: u32| (pixel / scale).checked_sub(MARGIN).map(|index| index as usize);
            let dark = module(y)
                .zip(module(x))
                .and_then(|(row, column)| self.modules.get(row)?.get(column))
                .copied()
                .unwrap_or(false);
            Luma([if dark { 0 } else { u8::MAX }])
        });
        let mut output = Vec::new();
        image.write_with_encoder(PngEncoder::new(&mut output)).map_err(|_| failed)?;
        Ok(output)
    }
}

impl fmt::Display for PhysicalDevicePairingQRCode {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let side = self.modules.len();
        write!(f, "PhysicalDevicePairingQRCode({side}x{side} modules)")
    }
}

impl fmt::Debug for PhysicalDevicePairingQRCode {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}
