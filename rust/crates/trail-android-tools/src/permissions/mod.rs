//! Runtime permissions of an app, through `pm` and `dumpsys package`.

mod android_permissions_change_signal;
mod android_permissions_tool_provider;

pub use android_permissions_tool_provider::{AndroidRuntimePermission, AndroidRuntimePermissionParser};
