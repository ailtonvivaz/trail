//! The library's C functions (`FoldDrawing.swift`).
#![allow(unsafe_code)]

use std::ffi::{CStr, CString, c_char, c_int, c_void};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::sync::{Arc, Mutex, PoisonError};

use tokio::sync::oneshot;

pub(crate) type Progress = Arc<dyn Fn(f64) + Send + Sync>;

type ProgressCallback = extern "C" fn(usize, f64);
type CompletionCallback = extern "C" fn(usize, i32, *const u8, isize);
type Start =
    unsafe extern "C" fn(*const u8, isize, *const u8, isize, usize, ProgressCallback, CompletionCallback) -> u64;
type Cancel = unsafe extern "C" fn(u64);
type RegisterDataDirectory = unsafe extern "C" fn(*const c_char);

/// How a drawing ended.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Answer {
    Done(Vec<u8>),
    Nothing,
    NoModel,
    Cancelled,
    Failed(String),
}

/// The library, loaded for as long as the process lives.
#[derive(Clone, Copy)]
pub(crate) struct Library {
    start: Start,
    cancel: Cancel,
}

impl Library {
    /// Loads the library, or says why it cannot be used.
    pub(crate) fn open(path: &Path, data_directory: &Path) -> Result<Self, String> {
        let name = CString::new(path.as_os_str().as_bytes()).map_err(|error| error.to_string())?;
        let data_directory = CString::new(data_directory.as_os_str().as_bytes()).map_err(|error| error.to_string())?;
        // SAFETY: the name is a C string that lives through the call. The handle is never closed.
        let handle = unsafe { libc::dlopen(name.as_ptr(), libc::RTLD_NOW as c_int) };
        if handle.is_null() {
            return Err(load_error());
        }
        // SAFETY: the three symbols have these C signatures in `FoldDrawing.swift`, and the library
        // stays loaded.
        unsafe {
            let start = std::mem::transmute::<*mut c_void, Start>(symbol(handle, c"trail_fold_start")?);
            let cancel = std::mem::transmute::<*mut c_void, Cancel>(symbol(handle, c"trail_fold_cancel")?);
            let register = std::mem::transmute::<*mut c_void, RegisterDataDirectory>(symbol(
                handle,
                c"trail_fold_register_data_directory",
            )?);
            register(data_directory.as_ptr());
            Ok(Self { start, cancel })
        }
    }

    /// Runs one drawing. Dropping the future cancels it.
    pub(crate) async fn run(self, request: Vec<u8>, picture: Option<Vec<u8>>, progress: Option<Progress>) -> Answer {
        let (answer, answered) = oneshot::channel();
        let context = Box::into_raw(Box::new(Context { answer: Mutex::new(Some(answer)), progress })) as usize;
        let id = {
            let picture = picture.as_deref().unwrap_or_default();
            // SAFETY: both buffers live through the call, which copies them. The completion runs
            // exactly once and takes the context back; no progress follows it.
            unsafe {
                (self.start)(
                    request.as_ptr(),
                    request.len().cast_signed(),
                    if picture.is_empty() { std::ptr::null() } else { picture.as_ptr() },
                    picture.len().cast_signed(),
                    context,
                    report_progress,
                    complete,
                )
            }
        };
        let _cancel = CancelOnDrop { library: self, id };
        // The library always answers; a lost answer can only be a drawing that went away.
        answered.await.unwrap_or(Answer::Cancelled)
    }
}

struct CancelOnDrop {
    library: Library,
    id: u64,
}

impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        // SAFETY: takes a number; one of a drawing that already ended does nothing.
        unsafe { (self.library.cancel)(self.id) }
    }
}

struct Context {
    answer: Mutex<Option<oneshot::Sender<Answer>>>,
    progress: Option<Progress>,
}

extern "C" fn report_progress(context: usize, fraction: f64) {
    // SAFETY: the context lives until the completion, which no progress follows.
    let context = unsafe { &*(context as *const Context) };
    if let Some(progress) = &context.progress {
        progress(fraction);
    }
}

extern "C" fn complete(context: usize, code: i32, bytes: *const u8, length: isize) {
    // SAFETY: the one completion of this drawing takes back the box `run` gave up.
    let context = unsafe { Box::from_raw(context as *mut Context) };
    let bytes = match usize::try_from(length) {
        // SAFETY: the library passes `length` readable bytes that live through this call.
        Ok(length) if !bytes.is_null() => unsafe { std::slice::from_raw_parts(bytes, length) }.to_vec(),
        _ => Vec::new(),
    };
    let answer = match code {
        0 => Answer::Done(bytes),
        1 => Answer::Nothing,
        2 => Answer::NoModel,
        3 => Answer::Cancelled,
        _ => Answer::Failed(String::from_utf8_lossy(&bytes).into_owned()),
    };
    let sender = context.answer.lock().unwrap_or_else(PoisonError::into_inner).take();
    if let Some(sender) = sender {
        // Nobody waits any more when the caller gave up: the drawing was cancelled.
        let _unheard = sender.send(answer);
    }
}

/// # Safety
/// `handle` is an open library.
unsafe fn symbol(handle: *mut c_void, name: &CStr) -> Result<*mut c_void, String> {
    // SAFETY: the caller's handle is open and the name is a C string.
    let found = unsafe { libc::dlsym(handle, name.as_ptr()) };
    if found.is_null() { Err(load_error()) } else { Ok(found) }
}

fn load_error() -> String {
    // SAFETY: `dlerror` gives null or a C string valid until the next call on this thread.
    unsafe {
        let error = libc::dlerror();
        if error.is_null() { "unknown".to_owned() } else { CStr::from_ptr(error).to_string_lossy().into_owned() }
    }
}
