//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::schema;
use crate::tool::Annotations;
use crate::tool::Tool;

pub(crate) fn probe_stream() -> Tool {
    Tool {
        name: "probe_stream".into(),
        title: "Probe Stream".into(),
        description:
            "Open and immediately close a Trail screen stream to verify Runtime R5 availability."
                .into(),
        input_schema: schema::root_object(
            &[(
                "deviceId",
                schema::described_string(
                    "Device selector: canonical ID, short reference, exact name, or unique platform. Uses TRAIL_DEVICE or automatic selection when omitted.",
                ),
            )],
            &[],
        ),
        annotations: Annotations {
            title: None,
            read_only_hint: true,
            destructive_hint: false,
            idempotent_hint: true,
            open_world_hint: false,
        },
        output_schema: Some(schema::root_object(
            &[
                ("deviceId", schema::string()),
                ("generation", schema::integer_range(Some(0), None)),
                ("reconnected", schema::boolean()),
                ("sessionId", schema::string()),
                ("streamId", schema::string()),
            ],
            &[
                "streamId",
                "deviceId",
                "sessionId",
                "generation",
                "reconnected",
            ],
        )),
        meta: None,
    }
}
