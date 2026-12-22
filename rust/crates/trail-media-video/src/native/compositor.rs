//! The compositor of a video's composition: each picture at a constant rate, drawn by a painter,
//! so turns and touches move even where the screen stood still.

use std::sync::Arc;

use objc2::rc::Retained;
use objc2::runtime::{AnyObject, NSObject, NSObjectProtocol, ProtocolObject};
use objc2::{AnyThread, ClassType, DefinedClass, define_class, msg_send};
use objc2_av_foundation::{
    AVAsynchronousVideoCompositionRequest, AVMutableVideoComposition, AVVideoCompositing,
    AVVideoCompositionInstructionProtocol, AVVideoCompositionRenderContext,
};
use objc2_core_foundation::CGSize;
use objc2_core_media::{CMTime, CMTimeRange};
use objc2_core_video::CVPixelBuffer;
use objc2_foundation::{NSArray, NSError, NSNumber, NSString, NSValue};
use trail_logging::LogValue;
use trail_runtime::VideoTimeMap;

use super::foundation::Settings;
use super::pixel;
use super::{pooled, time};
use crate::LOG;

pub(crate) const FRAMES_PER_SECOND: i32 = 30;

/// Draws one picture of the movie.
pub(crate) trait ScreenPainter: Send + Sync {
    /// Fills `output`, a canvas-sized 32BGRA picture, with the decoded panel at `t` nanoseconds of
    /// the recording.
    fn paint(&self, screen: Option<&CVPixelBuffer>, t: u64, output: &CVPixelBuffer);
}

/// What the compositor is told, for the whole movie.
pub(crate) struct Instruction {
    pub range: CMTimeRange,
    pub track_id: i32,
    pub painter: Arc<dyn ScreenPainter>,
    /// Turns the movie's time into the recording's, which the painter draws on.
    pub time_map: Option<VideoTimeMap>,
}

define_class!(
    // SAFETY: `NSObject` has no subclassing requirements and the class implements no `Drop`.
    #[unsafe(super(NSObject))]
    #[name = "TrailVideoCompositionInstruction"]
    #[ivars = Instruction]
    struct InstructionObject;

    // SAFETY: inherited from `NSObject`.
    unsafe impl NSObjectProtocol for InstructionObject {}

    // SAFETY: the signatures are the protocol's, and nothing changes after `init`.
    unsafe impl AVVideoCompositionInstructionProtocol for InstructionObject {
        #[unsafe(method(timeRange))]
        fn time_range(&self) -> CMTimeRange {
            self.ivars().range
        }

        #[unsafe(method(enablePostProcessing))]
        fn enable_post_processing(&self) -> bool {
            false
        }

        #[unsafe(method(containsTweening))]
        fn contains_tweening(&self) -> bool {
            true
        }

        #[unsafe(method_id(requiredSourceTrackIDs))]
        fn required_source_track_ids(&self) -> Option<Retained<NSArray<NSValue>>> {
            let id = NSNumber::new_i32(self.ivars().track_id);
            let id: &NSValue = &id;
            Some(NSArray::from_slice(&[id]))
        }

        #[unsafe(method(passthroughTrackID))]
        fn passthrough_track_id(&self) -> i32 {
            0
        }
    }
);

// SAFETY: every ivar is immutable and safe to read from any thread.
unsafe impl Send for InstructionObject {}
// SAFETY: as above.
unsafe impl Sync for InstructionObject {}

define_class!(
    // SAFETY: `NSObject` has no subclassing requirements and the class implements no `Drop`.
    #[unsafe(super(NSObject))]
    #[name = "TrailVideoCompositor"]
    struct Compositor;

    // SAFETY: inherited from `NSObject`.
    unsafe impl NSObjectProtocol for Compositor {}

    // SAFETY: the signatures are the protocol's, and the class keeps no state.
    unsafe impl AVVideoCompositing for Compositor {
        #[unsafe(method_id(sourcePixelBufferAttributes))]
        fn source_pixel_buffer_attributes(&self) -> Option<Retained<Settings>> {
            Some(buffer_settings())
        }

        #[unsafe(method_id(requiredPixelBufferAttributesForRenderContext))]
        fn required_pixel_buffer_attributes(&self) -> Retained<Settings> {
            buffer_settings()
        }

        #[unsafe(method(renderContextChanged:))]
        fn render_context_changed(&self, _context: &AVVideoCompositionRenderContext) {}

        #[unsafe(method(startVideoCompositionRequest:))]
        fn start_request(&self, request: &AVAsynchronousVideoCompositionRequest) {
            pooled(|| compose(request));
        }
    }
);

// SAFETY: the class has no ivars.
unsafe impl Send for Compositor {}
// SAFETY: as above.
unsafe impl Sync for Compositor {}

pub(crate) fn buffer_settings() -> Retained<Settings> {
    let attributes = pixel::attributes(None);
    let attributes: *const Settings = std::ptr::from_ref(&*attributes).cast();
    // SAFETY: a `CFDictionary` of strings is toll-free bridged to the settings dictionary, which
    // is retained before the Core Foundation reference goes.
    unsafe { Retained::retain(attributes.cast_mut()) }.expect("a live dictionary")
}

fn compose(request: &AVAsynchronousVideoCompositionRequest) {
    let fail = |reason: &str| {
        LOG.debug("Video composition frame failed", &[("error", LogValue::private(reason.to_owned()))]);
        let domain = NSString::from_str("TrailVideoCompositor");
        // SAFETY: a domain and a code with no user information.
        let error = unsafe { NSError::errorWithDomain_code_userInfo(&domain, 1, None) };
        // SAFETY: the request is alive and finished once.
        unsafe { request.finishWithError(&error) };
    };
    // SAFETY: the request is alive.
    let instruction: Retained<ProtocolObject<dyn AVVideoCompositionInstructionProtocol>> =
        unsafe { request.videoCompositionInstruction() };
    let object: &AnyObject = (*instruction).as_ref();
    let Some(instruction) = object.downcast_ref::<InstructionObject>() else {
        return fail("instruction");
    };
    let instruction = instruction.ivars();
    // SAFETY: the request is alive.
    let at = time::as_nanoseconds(unsafe { request.compositionTime() }).unwrap_or(0);
    let t = instruction.time_map.as_ref().map_or(at, |map| crate::time_map_editing::source_nanoseconds(map, at));
    // SAFETY: as above.
    let screen = unsafe { request.sourceFrameByTrackID(instruction.track_id) };
    // SAFETY: as above.
    let Some(output) = (unsafe { request.renderContext().newPixelBuffer() }) else {
        return fail("no output buffer");
    };
    instruction.painter.paint(screen.as_deref(), t, &output);
    // SAFETY: the request is alive and finished once.
    unsafe { request.finishWithComposedVideoFrame(&output) };
}

/// The composition that draws `instruction` at `canvas`.
pub(crate) fn video_composition(
    instruction: Instruction,
    canvas: (usize, usize),
) -> Retained<AVMutableVideoComposition> {
    let allocated = InstructionObject::alloc().set_ivars(instruction);
    // SAFETY: `NSObject`'s initializer.
    let instruction: Retained<InstructionObject> = unsafe { msg_send![super(allocated), init] };
    let instruction = ProtocolObject::from_retained(instruction);
    // SAFETY: a new composition configured before use; the compositor class implements the
    // protocol and is made with `init`.
    unsafe {
        let composition = AVMutableVideoComposition::videoComposition();
        composition.setCustomVideoCompositorClass(Some(Compositor::class()));
        composition.setFrameDuration(CMTime::new(1, FRAMES_PER_SECOND));
        composition.setRenderSize(CGSize::new(canvas.0 as f64, canvas.1 as f64));
        composition.setInstructions(&NSArray::from_retained_slice(&[instruction]));
        composition
    }
}
