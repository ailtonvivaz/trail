use std::ffi::CStr;

use trail_idevice as library;

use super::take_string;

#[test]
fn the_linked_library_implements_the_expected_abi() {
    assert_eq!(super::abi_version(), crate::TrailIdeviceLibrary::EXPECTED_ABI_VERSION);
}

#[test]
fn the_build_identity_names_the_vendored_base() {
    // SAFETY: a static NUL-terminated string.
    let identity = unsafe { CStr::from_ptr(library::trail_idevice_build_identity()) };
    assert!(identity.to_string_lossy().contains("idevice v0.1.68"));
}

#[test]
fn freeing_a_null_string_is_a_no_op_and_a_null_udid_returns_null() {
    // SAFETY: the ABI accepts null for each of these.
    unsafe {
        library::trail_idevice_string_free(std::ptr::null_mut());
        assert!(take_string(library::trail_idevice_restart_json(std::ptr::null(), 0)).is_none());
        library::trail_idevice_presence_close(std::ptr::null_mut());
        assert!(take_string(library::trail_idevice_lockdown_values_json(std::ptr::null(), 0)).is_none());
    }
}

#[test]
fn the_tools_leave_their_outputs_empty_for_a_null_generation() {
    let none = std::ptr::null();
    let bundle = c"com.example.app".as_ptr();
    let text = std::ptr::null();
    // SAFETY: the ABI accepts a null generation and answers nothing.
    unsafe {
        assert!(library::trail_idevice_generation_apps_json(none, false).is_null());
        assert!(library::trail_idevice_generation_app_launch_json(none, bundle, text, text, false).is_null());
        assert!(library::trail_idevice_generation_processes_json(none).is_null());
        assert!(library::trail_idevice_generation_process_signal_json(none, 1, 15).is_null());
        assert!(library::trail_idevice_generation_app_uninstall_json(none, bundle).is_null());
        let temporary = c"temporary".as_ptr();
        assert!(
            library::trail_idevice_generation_file_list_json(none, temporary, c"".as_ptr(), c"/".as_ptr()).is_null()
        );

        let mut data = std::ptr::null_mut();
        let mut length = 0;
        let mut out = std::ptr::null_mut();
        library::trail_idevice_generation_app_icon(none, bundle, 32, &mut data, &mut length, &mut out);
        assert!(data.is_null() && length == 0 && out.is_null());
        library::trail_idevice_generation_file_pull(
            none,
            temporary,
            c"".as_ptr(),
            c"a".as_ptr(),
            c"/Users/dev/trail-abi-test".as_ptr(),
            1_024,
            &mut out,
        );
        assert!(out.is_null());
        let (service, feature) = (c"service".as_ptr(), c"feature".as_ptr());
        library::trail_idevice_generation_coredevice_invoke(
            none,
            service,
            feature,
            text,
            std::ptr::null(),
            0,
            &mut data,
            &mut length,
            &mut out,
        );
        assert!(data.is_null() && length == 0 && out.is_null());
        let channel = library::trail_idevice_generation_coredevice_stream_open(
            none,
            service,
            feature,
            std::ptr::null(),
            0,
            None,
            std::ptr::null_mut(),
            &mut out,
        );
        assert!(channel.is_null() && out.is_null());
        library::trail_idevice_channel_close(std::ptr::null_mut(), &mut out);
        assert!(out.is_null());
        library::trail_idevice_generation_multitouch_json(none, std::ptr::null(), 0, &mut out);
        assert!(out.is_null());
        library::trail_idevice_generation_key_chord_json(none, std::ptr::null(), 0, &mut out);
        assert!(out.is_null());
    }
}
