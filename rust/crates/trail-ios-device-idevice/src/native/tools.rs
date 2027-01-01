//! The device tools of a generation: apps, processes, files, CoreDevice calls, logs, clipboard, settings and
//! performance channels. Every call blocks, bounded by the library.

use std::ffi::{c_char, c_void};

use trail_idevice as library;
use trail_idevice::{TrailIDeviceChannel, TrailIDeviceChannelCallback, TrailIDeviceGeneration};
use trail_ios_device_contracts::IosDeviceLogLines;

use super::{
    ChannelHandler, DataAnswer, NativeChannel, NativeGeneration, c_text, optional_pointer, take_bytes, take_string,
};

// Exported by the library without a Rust path to them. The generation and channel types are opaque here.
#[allow(improper_ctypes)]
unsafe extern "C" {
    fn trail_idevice_generation_foreground_processes_json(generation: *const TrailIDeviceGeneration) -> *mut c_char;
    fn trail_idevice_generation_notifications_open(
        generation: *const TrailIDeviceGeneration,
        names_json: *const c_char,
        callback: TrailIDeviceChannelCallback,
        context: *mut c_void,
        out_json: *mut *mut c_char,
    ) -> *mut TrailIDeviceChannel;
    fn trail_idevice_generation_process_termination_open(
        generation: *const TrailIDeviceGeneration,
        pid: u32,
        callback: TrailIDeviceChannelCallback,
        context: *mut c_void,
        out_json: *mut *mut c_char,
    ) -> *mut TrailIDeviceChannel;
}

/// What a channel open answers: `None` once the generation is closed.
pub(crate) type ChannelOpening = Option<(Option<NativeChannel>, Option<Vec<u8>>)>;

impl NativeGeneration {
    /// A call that returns its JSON answer; `None` once closed or when the library returned nothing.
    fn text(&self, body: impl FnOnce(*mut TrailIDeviceGeneration) -> *mut c_char) -> Option<Vec<u8>> {
        self.call(|handle| take_string(body(handle)))?
    }

    pub(crate) fn apps(&self, include_hidden: bool) -> Option<Vec<u8>> {
        // SAFETY: a live handle.
        self.text(|handle| unsafe { library::trail_idevice_generation_apps_json(handle, include_hidden) })
    }

    pub(crate) fn launch_app(
        &self,
        bundle: &str,
        arguments_json: &str,
        environment_json: &str,
        terminate_existing: bool,
    ) -> Option<Vec<u8>> {
        let (bundle, arguments, environment) = (c_text(bundle), c_text(arguments_json), c_text(environment_json));
        // SAFETY: a live handle and C strings alive across the call.
        self.text(|handle| unsafe {
            library::trail_idevice_generation_app_launch_json(
                handle,
                bundle.as_ptr(),
                arguments.as_ptr(),
                environment.as_ptr(),
                terminate_existing,
            )
        })
    }

    pub(crate) fn processes(&self) -> Option<Vec<u8>> {
        // SAFETY: a live handle.
        self.text(|handle| unsafe { library::trail_idevice_generation_processes_json(handle) })
    }

    pub(crate) fn foreground_processes(&self) -> Option<Vec<u8>> {
        // SAFETY: a live handle.
        self.text(|handle| unsafe { trail_idevice_generation_foreground_processes_json(handle) })
    }

    pub(crate) fn signal_process(&self, pid: u32, signal: u32) -> Option<Vec<u8>> {
        // SAFETY: a live handle.
        self.text(|handle| unsafe { library::trail_idevice_generation_process_signal_json(handle, pid, signal) })
    }

    pub(crate) fn uninstall_app(&self, bundle: &str) -> Option<Vec<u8>> {
        let bundle = c_text(bundle);
        // SAFETY: a live handle and a C string alive across the call.
        self.text(|handle| unsafe { library::trail_idevice_generation_app_uninstall_json(handle, bundle.as_ptr()) })
    }

    pub(crate) fn install_app(&self, path: &str) -> Option<Vec<u8>> {
        let path = c_text(path);
        // SAFETY: a live handle and a C string alive across the call.
        self.text(|handle| unsafe { library::trail_idevice_generation_app_install_json(handle, path.as_ptr()) })
    }

    pub(crate) fn app_details(&self, bundle: &str) -> Option<Vec<u8>> {
        let bundle = c_text(bundle);
        // SAFETY: a live handle and a C string alive across the call.
        self.text(|handle| unsafe { library::trail_idevice_generation_app_details_json(handle, bundle.as_ptr()) })
    }

    /// The PNG and the JSON answer; `None` once closed.
    pub(crate) fn app_icon(&self, bundle: &str, side: u32) -> Option<DataAnswer> {
        let bundle = c_text(bundle);
        self.call(|handle| {
            let mut data = std::ptr::null_mut();
            let mut length = 0;
            let mut out = std::ptr::null_mut();
            // SAFETY: a live handle, a C string alive across the call and valid out pointers.
            unsafe {
                library::trail_idevice_generation_app_icon(
                    handle,
                    bundle.as_ptr(),
                    side,
                    &mut data,
                    &mut length,
                    &mut out,
                );
            }
            (take_bytes(data, length), take_string(out))
        })
    }

    pub(crate) fn list_files(&self, domain: &str, identifier: &str, path: &str) -> Option<Vec<u8>> {
        let (domain, identifier, path) = (c_text(domain), c_text(identifier), c_text(path));
        // SAFETY: a live handle and C strings alive across the call.
        self.text(|handle| unsafe {
            library::trail_idevice_generation_file_list_json(
                handle,
                domain.as_ptr(),
                identifier.as_ptr(),
                path.as_ptr(),
            )
        })
    }

    pub(crate) fn pull_file(
        &self,
        domain: &str,
        identifier: &str,
        path: &str,
        destination: &str,
        max_bytes: u64,
    ) -> Option<Vec<u8>> {
        let (domain, identifier) = (c_text(domain), c_text(identifier));
        let (path, destination) = (c_text(path), c_text(destination));
        self.call(|handle| {
            let mut out = std::ptr::null_mut();
            // SAFETY: a live handle, C strings alive across the call and a valid out pointer.
            unsafe {
                library::trail_idevice_generation_file_pull(
                    handle,
                    domain.as_ptr(),
                    identifier.as_ptr(),
                    path.as_ptr(),
                    destination.as_ptr(),
                    max_bytes,
                    &mut out,
                );
            }
            take_string(out)
        })?
    }

    /// The answer plist and the JSON answer; `None` once closed.
    pub(crate) fn invoke(
        &self,
        service: &str,
        feature: Option<&str>,
        action: Option<&str>,
        input: &[u8],
    ) -> Option<DataAnswer> {
        let service = c_text(service);
        let (feature, action) = (feature.map(c_text), action.map(c_text));
        self.call(|handle| {
            let mut data = std::ptr::null_mut();
            let mut length = 0;
            let mut out = std::ptr::null_mut();
            // SAFETY: a live handle, C strings (or null) alive across the call, `input.len()` readable bytes and
            // valid out pointers.
            unsafe {
                library::trail_idevice_generation_coredevice_invoke(
                    handle,
                    service.as_ptr(),
                    optional_pointer(&feature),
                    optional_pointer(&action),
                    input.as_ptr(),
                    input.len(),
                    &mut data,
                    &mut length,
                    &mut out,
                );
            }
            (take_bytes(data, length), take_string(out))
        })
    }

    pub(crate) fn open_coredevice_stream(
        &self,
        service: &str,
        feature: &str,
        input: &[u8],
        handler: ChannelHandler,
    ) -> ChannelOpening {
        let (service, feature) = (c_text(service), c_text(feature));
        // SAFETY: a live handle, C strings and input alive across the call; the context lives with the channel.
        self.open_channel(handler, |handle, callback, context, out| unsafe {
            library::trail_idevice_generation_coredevice_stream_open(
                handle,
                service.as_ptr(),
                feature.as_ptr(),
                input.as_ptr(),
                input.len(),
                callback,
                context,
                out,
            )
        })
    }

    pub(crate) fn open_termination_monitor(&self, pid: u32, handler: ChannelHandler) -> ChannelOpening {
        // SAFETY: a live handle, a context that lives with the channel and a valid out pointer.
        self.open_channel(handler, |handle, callback, context, out| unsafe {
            trail_idevice_generation_process_termination_open(handle, pid, callback, context, out)
        })
    }

    pub(crate) fn open_notifications(&self, names_json: &str, handler: ChannelHandler) -> ChannelOpening {
        let names = c_text(names_json);
        // SAFETY: a live handle, a C string alive across the call and a context that lives with the channel.
        self.open_channel(handler, |handle, callback, context, out| unsafe {
            trail_idevice_generation_notifications_open(handle, names.as_ptr(), callback, context, out)
        })
    }

    pub(crate) fn open_regional_watch(&self, handler: ChannelHandler) -> ChannelOpening {
        // SAFETY: a live handle, a context that lives with the channel and a valid out pointer.
        self.open_channel(handler, |handle, callback, context, out| unsafe {
            library::trail_idevice_generation_regional_watch_open(handle, callback, context, out)
        })
    }

    pub(crate) fn open_os_trace(&self, pid: i64, lines: IosDeviceLogLines, handler: ChannelHandler) -> ChannelOpening {
        let open = match lines {
            IosDeviceLogLines::AllButDebug => library::trail_idevice_generation_os_trace_open_without_debug,
            IosDeviceLogLines::All => library::trail_idevice_generation_os_trace_open,
        };
        // SAFETY: a live handle, a context that lives with the channel and a valid out pointer.
        self.open_channel(handler, |handle, callback, context, out| unsafe {
            open(handle, pid, callback, context, out)
        })
    }

    pub(crate) fn write_log_archive(&self, start_unix: u64, size_limit: u64, destination: &str) -> Option<Vec<u8>> {
        let destination = c_text(destination);
        self.call(|handle| {
            let mut out = std::ptr::null_mut();
            // SAFETY: a live handle, a C string alive across the call and a valid out pointer.
            unsafe {
                library::trail_idevice_generation_log_archive_write(
                    handle,
                    start_unix,
                    size_limit,
                    destination.as_ptr(),
                    &mut out,
                );
            }
            take_string(out)
        })?
    }

    pub(crate) fn pasteboard(&self) -> Option<Vec<u8>> {
        // SAFETY: a live handle.
        self.text(|handle| unsafe { library::trail_idevice_generation_pasteboard_json(handle) })
    }

    pub(crate) fn set_pasteboard_text(&self, text: &str) -> Option<Vec<u8>> {
        let text = c_text(text);
        // SAFETY: a live handle and a C string alive across the call.
        self.text(|handle| unsafe { library::trail_idevice_generation_pasteboard_set_text_json(handle, text.as_ptr()) })
    }

    pub(crate) fn open_pasteboard_changes(&self, handler: ChannelHandler) -> ChannelOpening {
        // SAFETY: a live handle, a context that lives with the channel and a valid out pointer.
        self.open_channel(handler, |handle, callback, context, out| unsafe {
            library::trail_idevice_generation_pasteboard_changes_open(handle, callback, context, out)
        })
    }

    pub(crate) fn configuration(&self) -> Option<Vec<u8>> {
        // SAFETY: a live handle.
        self.text(|handle| unsafe { library::trail_idevice_generation_configuration_json(handle) })
    }

    pub(crate) fn set_configuration(&self, setting: &str, value_json: &str) -> Option<Vec<u8>> {
        let (setting, value) = (c_text(setting), c_text(value_json));
        // SAFETY: a live handle and C strings alive across the call.
        self.text(|handle| unsafe {
            library::trail_idevice_generation_configuration_set_json(handle, setting.as_ptr(), value.as_ptr())
        })
    }

    pub(crate) fn open_sysmontap(&self, pid: i64, interval: u32, handler: ChannelHandler) -> ChannelOpening {
        // SAFETY: a live handle, a context that lives with the channel and a valid out pointer.
        self.open_channel(handler, |handle, callback, context, out| unsafe {
            library::trail_idevice_generation_sysmontap_open(handle, pid, interval, callback, context, out)
        })
    }

    pub(crate) fn open_graphics(&self, interval: u32, handler: ChannelHandler) -> ChannelOpening {
        // SAFETY: a live handle, a context that lives with the channel and a valid out pointer.
        self.open_channel(handler, |handle, callback, context, out| unsafe {
            library::trail_idevice_generation_graphics_open(handle, interval, callback, context, out)
        })
    }

    pub(crate) fn open_http_archive(&self, pid: u32, handler: ChannelHandler) -> ChannelOpening {
        // SAFETY: a live handle, a context that lives with the channel and a valid out pointer.
        self.open_channel(handler, |handle, callback, context, out| unsafe {
            library::trail_idevice_generation_http_archive_open(handle, pid, callback, context, out)
        })
    }

    pub(crate) fn clear_http_archive(&self) -> Option<Vec<u8>> {
        // SAFETY: a live handle.
        self.text(|handle| unsafe { library::trail_idevice_generation_http_archive_clear_json(handle) })
    }
}
