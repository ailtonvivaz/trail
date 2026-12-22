//! The generation handle: opening, the round trips and input, and closing.

use std::ffi::{CStr, c_char, c_void};
use std::sync::{Arc, Mutex, PoisonError, RwLock};

use trail_idevice as library;
use trail_idevice::{TrailIDeviceGeneration, TrailIDeviceLocationSimulation, TrailIDeviceTouchContact};

use super::{Context, DataAnswer, Drain, Handle, c_text, end_on_thread, in_flight, lock, take_bytes, take_string};

/// The library's event code and its detail, on the generation thread.
pub(crate) type GenerationHandler = Box<dyn Fn(i32, Option<String>) + Send + Sync>;

unsafe extern "C" fn generation_event(context: *mut c_void, event: i32, detail: *const c_char) {
    if context.is_null() {
        return;
    }
    // SAFETY: the context is the handler `open` boxed, alive until close returned.
    let handler = unsafe { &*context.cast::<GenerationHandler>() };
    let detail = (!detail.is_null())
        // SAFETY: a non-null detail is a NUL-terminated string valid during this call.
        .then(|| unsafe { CStr::from_ptr(detail) }.to_string_lossy().into_owned());
    handler(event, detail);
}

struct Inner {
    state: Mutex<Option<(Handle<TrailIDeviceGeneration>, Context<GenerationHandler>)>>,
    /// Every blocking call holds it for reading; close takes it for writing before freeing the handle.
    calls: Drain,
    location: Mutex<Option<Handle<TrailIDeviceLocationSimulation>>>,
}

pub(crate) struct NativeGeneration {
    inner: Arc<Inner>,
}

impl NativeGeneration {
    /// Blocks until the library answered. Returns the generation, when one opened, and the JSON answer.
    pub(crate) fn open(udid: &str, transport: u32, handler: GenerationHandler) -> (Option<Self>, Option<Vec<u8>>) {
        let context = Context::new(handler);
        let udid = c_text(udid);
        let mut out = std::ptr::null_mut();
        // SAFETY: `udid` is a C string, `out` a valid pointer and the context outlives the generation.
        let handle = unsafe {
            library::trail_idevice_generation_open(
                udid.as_ptr(),
                transport,
                Some(generation_event),
                context.pointer(),
                &mut out,
            )
        };
        let json = take_string(out);
        // A failed open never calls back again, so its context goes with it here.
        let generation = (!handle.is_null()).then(|| Self {
            inner: Arc::new(Inner {
                state: Mutex::new(Some((Handle(handle), context))),
                calls: Arc::new(RwLock::new(())),
                location: Mutex::new(None),
            }),
        });
        (generation, json)
    }

    pub(crate) fn drain(&self) -> Drain {
        self.inner.calls.clone()
    }

    /// A blocking library call with the live handle; `None` once closed.
    pub(super) fn call<R>(&self, body: impl FnOnce(*mut TrailIDeviceGeneration) -> R) -> Option<R> {
        let _call = in_flight(&self.inner.calls);
        // Read under the lock, called outside it: only `close` frees the handle, after the calls in flight.
        let handle = lock(&self.inner.state).as_ref().map(|(handle, _)| *handle)?;
        Some(body(handle.0))
    }

    pub(crate) fn is_alive(&self) -> bool {
        lock(&self.inner.state).as_ref().is_some_and(|(handle, _)| {
            // SAFETY: the handle is live while the lock is held; the call does not block.
            unsafe { library::trail_idevice_generation_is_alive(handle.0) }
        })
    }

    pub(crate) fn lock_state(&self) -> Option<i32> {
        lock(&self.inner.state).as_ref().map(|(handle, _)| {
            // SAFETY: the handle is live while the lock is held; the call does not block.
            unsafe { library::trail_idevice_generation_lock_state(handle.0) }
        })
    }

    pub(crate) fn ping(&self) -> Option<Vec<u8>> {
        // SAFETY: `call` hands a live handle.
        self.call(|handle| take_string(unsafe { library::trail_idevice_generation_ping_json(handle) }))?
    }

    /// Runs a call that writes its JSON answer to an out parameter.
    fn answer(&self, body: impl FnOnce(*mut TrailIDeviceGeneration, *mut *mut c_char)) -> Option<Vec<u8>> {
        self.call(|handle| {
            let mut out = std::ptr::null_mut();
            body(handle, &mut out);
            take_string(out)
        })?
    }

    pub(crate) fn media_status(&self) -> Option<Vec<u8>> {
        // SAFETY: a live handle and a valid out pointer.
        self.answer(|handle, out| unsafe { library::trail_idevice_generation_media_status_json(handle, out) })
    }

    pub(crate) fn stop_media_session(&self, session: &str) -> Option<Vec<u8>> {
        let session = c_text(session);
        // SAFETY: a live handle, a C string alive across the call and a valid out pointer.
        self.answer(|handle, out| unsafe {
            library::trail_idevice_generation_media_stop_session_json(handle, session.as_ptr(), out);
        })
    }

    /// The PNG and the JSON answer; `None` once closed.
    pub(crate) fn screenshot(&self) -> Option<DataAnswer> {
        self.call(|handle| {
            let mut data = std::ptr::null_mut();
            let mut length = 0;
            let mut out = std::ptr::null_mut();
            // SAFETY: a live handle and valid out pointers.
            unsafe { library::trail_idevice_generation_screenshot(handle, &mut data, &mut length, &mut out) };
            (take_bytes(data, length), take_string(out))
        })
    }

    pub(crate) fn touch(&self, phase: i32, x: u16, y: u16) -> Option<Vec<u8>> {
        // SAFETY: a live handle and a valid out pointer.
        self.answer(|handle, out| unsafe { library::trail_idevice_generation_touch_json(handle, phase, x, y, out) })
    }

    pub(crate) fn multitouch(&self, contacts: &[TrailIDeviceTouchContact]) -> Option<Vec<u8>> {
        // SAFETY: a live handle, `contacts.len()` readable contacts and a valid out pointer.
        self.answer(|handle, out| unsafe {
            library::trail_idevice_generation_multitouch_json(handle, contacts.as_ptr(), contacts.len(), out);
        })
    }

    pub(crate) fn edge(&self, phase: i32, x: u16, y: u16, edge: i32) -> Option<Vec<u8>> {
        // SAFETY: a live handle and a valid out pointer.
        self.answer(|handle, out| unsafe {
            library::trail_idevice_generation_edge_json(handle, phase, x, y, edge, out);
        })
    }

    pub(crate) fn button(&self, page: u16, usage: u16, edge: i32) -> Option<Vec<u8>> {
        // SAFETY: a live handle and a valid out pointer.
        self.answer(|handle, out| unsafe {
            library::trail_idevice_generation_button_json(handle, page, usage, edge, out);
        })
    }

    pub(crate) fn key(&self, usage: u16, edge: i32) -> Option<Vec<u8>> {
        // SAFETY: a live handle and a valid out pointer.
        self.answer(|handle, out| unsafe { library::trail_idevice_generation_key_json(handle, usage, edge, out) })
    }

    pub(crate) fn key_chord(&self, usages: &[u16]) -> Option<Vec<u8>> {
        // SAFETY: a live handle, `usages.len()` readable usages and a valid out pointer.
        self.answer(|handle, out| unsafe {
            library::trail_idevice_generation_key_chord_json(handle, usages.as_ptr(), usages.len(), out);
        })
    }

    pub(crate) fn orientation(&self, request: i32) -> Option<Vec<u8>> {
        // SAFETY: a live handle and a valid out pointer.
        self.answer(|handle, out| unsafe { library::trail_idevice_generation_orientation_json(handle, request, out) })
    }

    /// Moves the held location simulation, opening one when none is held. `is_failure` reads an answer: a held
    /// simulation whose task ended never recovers, so it is ended and the next call opens another.
    pub(crate) fn simulate_location(
        &self,
        latitude: f64,
        longitude: f64,
        is_failure: fn(&[u8]) -> bool,
    ) -> Option<Vec<u8>> {
        self.call(|handle| {
            let mut held = lock(&self.inner.location);
            let mut out = std::ptr::null_mut();
            if let Some(current) = *held {
                // SAFETY: the simulation is live while its lock is held; `out` is valid.
                unsafe { library::trail_idevice_location_simulation_set(current.0, latitude, longitude, &mut out) };
                let answer = take_string(out);
                if answer.as_deref().is_none_or(is_failure) {
                    *held = None;
                    close_location(current, is_failure);
                }
                return answer;
            }
            // SAFETY: a live generation handle and a valid out pointer.
            let opened = unsafe {
                library::trail_idevice_generation_location_simulation_open(handle, latitude, longitude, &mut out)
            };
            *held = (!opened.is_null()).then_some(Handle(opened));
            take_string(out)
        })?
    }

    pub(crate) fn clear_location(&self, is_failure: fn(&[u8]) -> bool) -> Option<Vec<u8>> {
        self.call(|handle| {
            let mut held = lock(&self.inner.location);
            if let Some(current) = held.take() {
                let mut out = std::ptr::null_mut();
                // SAFETY: taken out of its owner, so closed once; `out` is valid.
                unsafe { library::trail_idevice_location_simulation_close(current.0, &mut out) };
                // Confirmed by the device: done. Otherwise a standalone clear follows.
                if let Some(answer) = take_string(out)
                    && !is_failure(&answer)
                {
                    return Some(answer);
                }
                crate::STATE_LOG
                    .debug("the held location simulation did not confirm its clear; clearing standalone", &[]);
            }
            // SAFETY: a live generation handle.
            take_string(unsafe { library::trail_idevice_generation_location_clear_json(handle) })
        })?
    }

    /// Waits for the calls in flight, ends the held location simulation while the device can still be reached,
    /// then closes the tunnel. Idempotent; no event is delivered after it returns.
    pub(crate) fn close(&self, is_failure: fn(&[u8]) -> bool) {
        close(&self.inner, is_failure);
    }
}

fn close(inner: &Inner, is_failure: fn(&[u8]) -> bool) {
    let taken = lock(&inner.state).take();
    let Some((handle, context)) = taken else { return };
    let _exclusive = inner.calls.write().unwrap_or_else(PoisonError::into_inner);
    let held = lock(&inner.location).take();
    if let Some(held) = held {
        close_location(held, is_failure);
    }
    // SAFETY: taken out of its owner, so closed once, with no call in flight.
    unsafe { library::trail_idevice_generation_close(handle.0) };
    drop(context);
}

fn close_location(held: Handle<TrailIDeviceLocationSimulation>, is_failure: fn(&[u8]) -> bool) {
    let mut out = std::ptr::null_mut();
    // SAFETY: the caller took the handle out of its owner, so it is closed once.
    unsafe { library::trail_idevice_location_simulation_close(held.0, &mut out) };
    if take_string(out).is_some_and(|answer| is_failure(&answer)) {
        crate::STATE_LOG.debug("a location simulation did not confirm its clear on close", &[]);
    }
}

impl Drop for NativeGeneration {
    fn drop(&mut self) {
        if lock(&self.inner.state).is_none() {
            return;
        }
        crate::GENERATION_LOG.warning("physical device generation dropped without close", &[]);
        let inner = self.inner.clone();
        // Without a way to read answers here, an unconfirmed clear is not told apart.
        end_on_thread(move || close(&inner, |_| false));
    }
}
