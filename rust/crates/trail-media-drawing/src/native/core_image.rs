//! Core Image: the images a video's picture is composed from, on the GPU.

use std::sync::OnceLock;

use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2_core_foundation::{CGAffineTransform, CGPoint, CGRect, CGSize};
use objc2_core_image::{CIColor, CIContext, CIImage, kCIContextCacheIntermediates, kCIContextName, kCIFormatBGRA8};
use objc2_core_video::{CVImageBufferGetCleanRect, CVPixelBuffer};
use objc2_foundation::{NSDictionary, NSNumber, NSString};

use super::picture::Picture;
use super::srgb_space;
use crate::video_caption_strips::VideoCaptionStrips;

struct Context(Retained<CIContext>);

// SAFETY: Core Image documents `CIContext` as immutable and safe to share between threads.
unsafe impl Send for Context {}
// SAFETY: as above.
unsafe impl Sync for Context {}

fn context() -> &'static CIContext {
    static CONTEXT: OnceLock<Context> = OnceLock::new();
    let context = CONTEXT.get_or_init(|| {
        let cache = NSNumber::new_bool(false);
        let name = NSString::from_str("TrailClip");
        // SAFETY: constants Core Image exports for the life of the process.
        let keys = unsafe { [kCIContextCacheIntermediates, kCIContextName] };
        let values: [&AnyObject; 2] = [&cache, &name];
        let options = NSDictionary::from_slices(&keys, &values);
        // SAFETY: each option has the type its key takes.
        Context(unsafe { CIContext::contextWithOptions(Some(&options)) })
    });
    &context.0
}

/// A `CIImage`: a recipe, y up.
#[derive(Clone)]
pub(crate) struct Layer(Retained<CIImage>);

// SAFETY: Core Image documents `CIImage` as immutable and safe to share between threads.
unsafe impl Send for Layer {}
// SAFETY: as above.
unsafe impl Sync for Layer {}

fn filtered(image: &CIImage, filter: &str) -> Retained<CIImage> {
    // SAFETY: a built-in filter taking only the input image.
    unsafe { image.imageByApplyingFilter(&NSString::from_str(filter)) }
}

impl Layer {
    pub(crate) fn picture(&self, area: CGRect) -> Option<Picture> {
        let space = srgb_space()?;
        // SAFETY: `kCIFormatBGRA8` is a constant of Core Image; the image and space are alive.
        unsafe { context().createCGImage_fromRect_format_colorSpace(&self.0, area, kCIFormatBGRA8, Some(&space)) }
            .map(|image| Picture::from_cg(image.into()))
    }

    pub(crate) fn render(&self, output: &CVPixelBuffer, area: CGRect) {
        let space = srgb_space();
        // SAFETY: the image, buffer and space are alive for the call.
        unsafe { context().render_toCVPixelBuffer_bounds_colorSpace(&self.0, output, area, space.as_deref()) };
    }

    pub(crate) fn of(picture: &Picture) -> Self {
        // SAFETY: the image is immutable and retained by Core Image.
        Self(unsafe { CIImage::imageWithCGImage(picture.cg()) })
    }

    pub(crate) fn buffer(buffer: &CVPixelBuffer, visible: Option<(f64, f64)>) -> Self {
        // SAFETY: Core Image retains the buffer.
        let image = Self(unsafe { CIImage::imageWithCVPixelBuffer(buffer) });
        let extent = image.extent();
        let clean = CVImageBufferGetCleanRect(buffer);
        let (width, height) = (clean.size.width, clean.size.height);
        if width > 0.0 && height > 0.0 && (width < extent.size.width || height < extent.size.height) {
            // The clean rect is top-left (y down); a `CIImage` is bottom-left (y up).
            return image.cropped(CGRect {
                origin: CGPoint { x: clean.origin.x, y: extent.size.height - (clean.origin.y + height) },
                size: CGSize { width, height },
            });
        }
        if let Some((width, height)) = visible
            && width > 0.0
            && height > 0.0
            && width <= extent.size.width
            && height <= extent.size.height
            && (width < extent.size.width || height < extent.size.height)
        {
            return image.cropped(CGRect {
                origin: CGPoint { x: 0.0, y: extent.size.height - height },
                size: CGSize { width, height },
            });
        }
        image
    }

    pub(crate) fn color(red: f64, green: f64, blue: f64) -> Self {
        // SAFETY: three numbers make a color, and a color makes an image.
        Self(unsafe { CIImage::imageWithColor(&CIColor::colorWithRed_green_blue(red, green, blue)) })
    }

    pub(crate) fn black() -> Self {
        // SAFETY: a constant color of Core Image.
        Self(unsafe { CIImage::imageWithColor(&CIColor::blackColor()) })
    }

    pub(crate) fn clear() -> Self {
        // SAFETY: a constant color of Core Image.
        Self(unsafe { CIImage::imageWithColor(&CIColor::clearColor()) })
    }

    pub(crate) fn extent(&self) -> CGRect {
        // SAFETY: reads a property of an immutable image.
        unsafe { self.0.extent() }
    }

    pub(crate) fn cropped(&self, area: CGRect) -> Self {
        // SAFETY: takes a rect by value.
        Self(unsafe { self.0.imageByCroppingToRect(area) })
    }

    pub(crate) fn transformed(&self, transform: CGAffineTransform) -> Self {
        // SAFETY: takes a transform by value.
        Self(unsafe { self.0.imageByApplyingTransform(transform) })
    }

    pub(crate) fn downsampled(&self, transform: CGAffineTransform) -> Self {
        // SAFETY: takes a transform and a flag by value.
        Self(unsafe { self.0.imageByApplyingTransform_highQualityDownsample(transform, true) })
    }

    /// This image over `below`.
    pub(crate) fn over(&self, below: &Layer) -> Self {
        // SAFETY: both images are alive.
        Self(unsafe { self.0.imageByCompositingOverImage(&below.0) })
    }

    /// What `mask` (gray) shows of this image, transparent elsewhere.
    pub(crate) fn masked(&self, mask: &Layer) -> Self {
        // SAFETY: a constant image of Core Image.
        let empty = unsafe { CIImage::emptyImage() };
        let background = NSString::from_str("inputBackgroundImage");
        let mask_key = NSString::from_str("inputMaskImage");
        let values: [&AnyObject; 2] = [&empty, &mask.0];
        let parameters = NSDictionary::from_slices(&[&*background, &*mask_key], &values);
        // SAFETY: both parameters of the filter are images.
        Self(unsafe {
            self.0.imageByApplyingFilter_withInputParameters(&NSString::from_str("CIBlendWithMask"), &parameters)
        })
    }

    /// This picture with the caption said at `seconds` over it. Blended in sRGB, as a bitmap
    /// blends, so the strip has the same shade everywhere: Core Image otherwise blends in linear
    /// light, which leaves it lighter.
    pub(crate) fn captioned(self, captions: &VideoCaptionStrips, seconds: f64) -> Self {
        let Some(strip) = captions.strip(seconds) else { return self };
        let extent = self.extent();
        let caption = Layer::of(&strip.image).transformed(CGAffineTransform {
            a: 1.0,
            b: 0.0,
            c: 0.0,
            d: 1.0,
            tx: strip.frame.origin.x,
            ty: strip.frame.origin.y,
        });
        let caption = Layer(filtered(&caption.0, "CILinearToSRGBToneCurve"));
        let below = Layer(filtered(&self.0, "CILinearToSRGBToneCurve"));
        Layer(filtered(&caption.over(&below).0, "CISRGBToneCurveToLinear")).cropped(extent)
    }
}
