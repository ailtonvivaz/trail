//! How many bits a second an export spends.

/// A full export keeps detail (at least 4 Mb/s); a preview, small and only to be watched, spends a
/// third of that per pixel.
pub fn average_bit_rate(canvas: (usize, usize), preview: bool) -> usize {
    let pixels = canvas.0 * canvas.1;
    if preview { pixels.max(800_000) } else { (pixels * 3).max(4_000_000) }
}
