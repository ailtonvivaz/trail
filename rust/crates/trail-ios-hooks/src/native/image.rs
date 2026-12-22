//! Pictures through CoreGraphics, ImageIO, CoreImage and CoreVideo.

use std::ffi::c_void;
use std::path::Path;
use std::ptr::NonNull;

use objc2::AnyThread as _;
use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2_core_foundation::{CFData, CFDictionary, CFMutableData, CFNumber, CFRetained, CFString, CFType, CFURL};
use objc2_core_graphics::{
    CGBitmapContextCreate, CGBitmapInfo, CGColorRenderingIntent, CGColorSpace, CGContext, CGDataProvider, CGImage,
    CGImageAlphaInfo, CGImageByteOrderInfo, CGInterpolationQuality, kCGColorSpaceSRGB,
};
use objc2_core_image::{
    CIContext, CIDetector, CIDetectorAccuracy, CIDetectorAccuracyHigh, CIDetectorTypeQRCode, CIImage, CIQRCodeFeature,
};
use objc2_core_video::CVPixelBuffer;
use objc2_foundation::{NSDictionary, NSString};
use objc2_image_io::{
    CGImageDestination, CGImageSource, kCGImageDestinationLossyCompressionQuality, kCGImageSourceShouldCacheImmediately,
};
use trail_ios_toolchain::native::pooled;

use crate::camera_frame_composer::{CameraPixelGeometry, CameraPixelRect};

/// A decoded picture.
#[derive(Debug)]
pub struct CameraImage(CFRetained<CGImage>);

// SAFETY: a `CGImage` is immutable once created, and CoreFoundation's reference counting is atomic.
unsafe impl Send for CameraImage {}
// SAFETY: see above.
unsafe impl Sync for CameraImage {}

impl CameraImage {
    /// The first picture of an image file.
    pub fn load(path: &Path) -> Option<Self> {
        pooled(|| {
            let url = CFURL::from_file_path(path)?;
            // SAFETY: a null options dictionary is allowed.
            let source = unsafe { CGImageSource::with_url(&url, None) }?;
            // SAFETY: the key is a constant string of ImageIO.
            let key: &CFString = unsafe { kCGImageSourceShouldCacheImmediately };
            let value = objc2_core_foundation::CFBoolean::new(true);
            let options = CFDictionary::<CFString, CFType>::from_slices(&[key], &[value.as_ref()]);
            // SAFETY: the options hold ImageIO keys with the documented value types.
            let image = unsafe { source.image_at_index(0, Some(options.as_opaque())) }?;
            Some(Self(image))
        })
    }

    /// A picture over a copy of `bytes`: 32-bit pixels in sRGB laid out as `info` says.
    fn from_pixels(bytes: &[u8], width: usize, height: usize, bytes_per_row: usize, info: u32) -> Option<Self> {
        if width == 0 || height == 0 || bytes_per_row < width.checked_mul(4)? {
            return None;
        }
        if bytes.len() < bytes_per_row.checked_mul(height)? {
            return None;
        }
        let data = CFData::from_bytes(bytes);
        let provider = CGDataProvider::with_cf_data(Some(&data))?;
        let space = srgb()?;
        // SAFETY: the decode array is null and the provider holds `bytes_per_row * height` bytes.
        let image = unsafe {
            CGImage::new(
                width,
                height,
                8,
                32,
                bytes_per_row,
                Some(&space),
                CGBitmapInfo(info),
                Some(&provider),
                std::ptr::null(),
                true,
                CGColorRenderingIntent::RenderingIntentDefault,
            )
        }?;
        Some(Self(image))
    }

    /// A picture from the arena's BGRA pixels.
    pub fn from_bgra(bytes: &[u8], width: usize, height: usize, bytes_per_row: usize) -> Option<Self> {
        Self::from_pixels(bytes, width, height, bytes_per_row, bgra_info())
    }

    /// A picture from RGBA pixels, row 0 on top.
    #[cfg(test)]
    pub fn from_rgba(bytes: &[u8], width: usize, height: usize) -> Option<Self> {
        Self::from_pixels(bytes, width, height, width * 4, CGImageAlphaInfo::Last.0)
    }

    /// A camera's or a video's pixel buffer, color managed through CoreImage.
    pub fn from_pixel_buffer(context: &CameraImageContext, buffer: &CVPixelBuffer) -> Option<Self> {
        pooled(|| {
            // SAFETY: the pixel buffer is a live buffer handed out by AVFoundation.
            let image = unsafe { CIImage::imageWithCVPixelBuffer(buffer) };
            // SAFETY: the image was just made and its extent is finite.
            let created = unsafe { context.0.createCGImage_fromRect(&image, image.extent()) }?;
            let created = NonNull::new(Retained::into_raw(created))?;
            // SAFETY: the one reference `created` owned moves to the `CFRetained`; a `CGImage` is
            // released the same way by both.
            Some(Self(unsafe { CFRetained::from_raw(created) }))
        })
    }

    pub fn width(&self) -> usize {
        CGImage::width(Some(&self.0))
    }

    pub fn height(&self) -> usize {
        CGImage::height(Some(&self.0))
    }

    /// Draws the picture over black into `pixels`, a BGRA buffer of the geometry's size.
    ///
    /// Row 0 of a bitmap context's backing store is the top of the picture, which every consumer
    /// expects. The context is not flipped: its user space is bottom-left, so an upright draw
    /// already lands upright in memory. Only the destination rect is converted from the top-left
    /// convention of `content`. `mirror` flips the picture around the center of its own content
    /// rect, never the whole frame: the letterbox stays where it is.
    pub(crate) fn draw_into(
        &self,
        pixels: &mut [u8],
        geometry: CameraPixelGeometry,
        content: CameraPixelRect,
        mirror: bool,
    ) -> bool {
        let (Ok(width), Ok(height)) = (usize::try_from(geometry.width), usize::try_from(geometry.height)) else {
            return false;
        };
        if pixels.len() != width.saturating_mul(height).saturating_mul(4) {
            return false;
        }
        pooled(|| {
            let Some(space) = srgb() else { return false };
            // SAFETY: the buffer is `width * height * 4` bytes, checked above, and outlives the
            // context, which is released at the end of this closure.
            let context = unsafe {
                CGBitmapContextCreate(
                    pixels.as_mut_ptr().cast::<c_void>(),
                    width,
                    height,
                    8,
                    width * 4,
                    Some(&space),
                    bgra_info(),
                )
            };
            let Some(context) = context else { return false };
            let context = Some(&*context);
            // The guest ignores the alpha byte; 0xff keeps the frame valid for consumers that
            // keep it. BGRA black is therefore 00 00 00 ff.
            CGContext::set_rgb_fill_color(context, 0.0, 0.0, 0.0, 1.0);
            CGContext::fill_rect(context, rect(0, 0, geometry.width, geometry.height));
            CGContext::set_interpolation_quality(context, CGInterpolationQuality::High);
            if mirror {
                let center = content.x as f64 + content.width as f64 / 2.0;
                CGContext::translate_ctm(context, center, 0.0);
                CGContext::scale_ctm(context, -1.0, 1.0);
                CGContext::translate_ctm(context, -center, 0.0);
            }
            let bottom = geometry.height - content.y - content.height;
            CGContext::draw_image(context, rect(content.x, bottom, content.width, content.height), Some(&self.0));
            true
        })
    }

    /// The picture encoded as PNG, or as JPEG at a preview's quality.
    pub fn encode(&self, jpeg: bool) -> Option<Vec<u8>> {
        pooled(|| {
            let data = CFMutableData::new(None, 0)?;
            let kind = CFString::from_static_str(if jpeg { "public.jpeg" } else { "public.png" });
            // SAFETY: the data and type are live and the options are null.
            let destination = unsafe { CGImageDestination::with_data(&data, &kind, 1, None) }?;
            let properties = jpeg.then(|| {
                // SAFETY: the key is a constant string of ImageIO.
                let key: &CFString = unsafe { kCGImageDestinationLossyCompressionQuality };
                let quality = CFNumber::new_f64(0.7);
                CFDictionary::<CFString, CFType>::from_slices(&[key], &[quality.as_ref()])
            });
            // SAFETY: the properties hold ImageIO keys with the documented value types.
            unsafe { destination.add_image(&self.0, properties.as_ref().map(|p| p.as_opaque())) };
            // SAFETY: one image was added, as declared at creation.
            unsafe { destination.finalize() }.then(|| data.to_vec())
        })
    }

    /// The message of each QR code CoreImage finds; `None` for a feature without one. `None` as a
    /// whole when the detector cannot be made.
    pub fn qr_messages(&self) -> Option<Vec<Option<String>>> {
        pooled(|| {
            // SAFETY: constants of CoreImage.
            let (kind, accuracy_key, accuracy): (&NSString, &NSString, &NSString) =
                unsafe { (CIDetectorTypeQRCode, CIDetectorAccuracy, CIDetectorAccuracyHigh) };
            let accuracy: &AnyObject = accuracy.as_ref();
            let options = NSDictionary::from_slices(&[accuracy_key], &[accuracy]);
            // SAFETY: the options hold a detector key with its documented value.
            let detector = unsafe { CIDetector::detectorOfType_context_options(kind, None, Some(&options)) }?;
            // SAFETY: the image is a live `CGImage`.
            let image = unsafe { CIImage::initWithCGImage(CIImage::alloc(), &self.0) };
            // SAFETY: the detector and image are live.
            let features = unsafe { detector.featuresInImage(&image) };
            let messages = features
                .iter()
                .map(|feature| {
                    let code = feature.downcast_ref::<CIQRCodeFeature>()?;
                    // SAFETY: the feature is a QR code feature, checked by the downcast.
                    unsafe { code.messageString() }.map(|message| message.to_string())
                })
                .collect();
            Some(messages)
        })
    }
}

/// CoreImage's renderer, made once per producer.
pub struct CameraImageContext(Retained<CIContext>);

// SAFETY: a `CIContext` is immutable and documented as safe to use from any thread.
unsafe impl Send for CameraImageContext {}
// SAFETY: see above.
unsafe impl Sync for CameraImageContext {}

impl CameraImageContext {
    pub fn new() -> Self {
        // SAFETY: a context with default options.
        pooled(|| Self(unsafe { CIContext::contextWithOptions(None) }))
    }
}

impl Default for CameraImageContext {
    fn default() -> Self {
        Self::new()
    }
}

/// Little-endian 32-bit words with the alpha byte skipped: B, G, R, A in memory.
fn bgra_info() -> u32 {
    CGImageByteOrderInfo::Order32Little.0 | CGImageAlphaInfo::NoneSkipFirst.0
}

fn srgb() -> Option<CFRetained<CGColorSpace>> {
    // SAFETY: the name is a constant string of CoreGraphics.
    let name: &CFString = unsafe { kCGColorSpaceSRGB };
    CGColorSpace::with_name(Some(name))
}

fn rect(x: i64, y: i64, width: i64, height: i64) -> objc2_core_foundation::CGRect {
    objc2_core_foundation::CGRect::new(
        objc2_core_foundation::CGPoint::new(x as f64, y as f64),
        objc2_core_foundation::CGSize::new(width as f64, height as f64),
    )
}
