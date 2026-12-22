//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::schema;
use crate::support;
use crate::tool::Tool;

pub(crate) fn restart_adb_server() -> Tool {
    Tool {
        name: "restart_adb_server".into(),
        title: "Restart the adb server".into(),
        description: "Restarts the adb server physical Android devices connect through (adb kill-server, then adb start-server), the same as `trail doctor --fix adb-server --confirm`. Use it when run_doctor reports an adb server Trail did not start (for example other_program) and the device's Wi-Fi route does not come back. Restarting the adb server disconnects other programs that use adb for about a second; they reconnect by themselves. Needs the user's yes: pass confirm: true only after they agreed. Fails capability_unavailable without an Android SDK and host_transport_unavailable (retryable) when the server did not come back.".into(),
        input_schema: schema::root_object(&[], &[]),
        annotations: support::mutating_annotations("Restart the adb server", true, false),
        output_schema: Some(schema::root_object(&[("restarted", schema::boolean())], &["restarted"])),
        meta: None,
    }
}
