//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, reference_seconds, structured};
use serde::Deserialize;

pub(crate) fn sample_performance() -> Tool {
    Tool {
        name: "sample_performance".into(),
        title: "Sample Performance".into(),
        description: "Captures one finite CPU and resident-memory sample for a selected process.".into(),
        input_schema: schema::root_object(
            &[
                ("applicationId", schema::string()),
                ("deviceId", support::device_id_schema()),
                ("processId", schema::integer()),
            ],
            &[],
        ),
        annotations: support::read_only_annotations("Sample Performance"),
        output_schema: Some(schema::root_object(
            &[
                ("applicationId", schema::string()),
                ("capturedAt", schema::number()),
                ("deviceId", schema::string()),
                ("diagnostics", common::diagnostics()),
                ("generation", schema::integer_range(Some(0), None)),
                ("metadata", common::response_metadata()),
                (
                    "metrics",
                    schema::object(
                        &[
                            ("cpuPercent", schema::number()),
                            (
                                "diskIo",
                                schema::object(
                                    &[
                                        ("readBytes", schema::integer_range(Some(0), None)),
                                        ("readBytesPerSecond", schema::number()),
                                        ("writtenBytes", schema::integer_range(Some(0), None)),
                                        ("writtenBytesPerSecond", schema::number()),
                                    ],
                                    &[],
                                ),
                            ),
                            (
                                "frames",
                                schema::object(
                                    &[
                                        ("droppedFrameCount", schema::integer()),
                                        ("frameDeadlineMilliseconds", schema::number()),
                                        ("jankPercent", schema::number()),
                                        ("p50Milliseconds", schema::number()),
                                        ("p90Milliseconds", schema::number()),
                                        ("p95Milliseconds", schema::number()),
                                        ("p99Milliseconds", schema::number()),
                                        ("refreshRateHz", schema::number()),
                                        ("totalFrameCount", schema::integer()),
                                    ],
                                    &[],
                                ),
                            ),
                            (
                                "hang",
                                schema::object(
                                    &[
                                        ("observedStallMilliseconds", schema::number()),
                                        ("reasonCode", schema::string()),
                                        ("state", schema::enumeration(&["responsive", "stale", "hung"])),
                                    ],
                                    &["state"],
                                ),
                            ),
                            (
                                "memory",
                                schema::object(
                                    &[
                                        ("codeBytes", schema::integer_range(Some(0), None)),
                                        ("graphicsBytes", schema::integer_range(Some(0), None)),
                                        ("javaHeapBytes", schema::integer_range(Some(0), None)),
                                        ("nativeHeapBytes", schema::integer_range(Some(0), None)),
                                        ("peakPhysicalFootprintBytes", schema::integer_range(Some(0), None)),
                                        ("physicalFootprintBytes", schema::integer_range(Some(0), None)),
                                        ("stackBytes", schema::integer_range(Some(0), None)),
                                        ("systemBytes", schema::integer_range(Some(0), None)),
                                        ("totalPSSBytes", schema::integer_range(Some(0), None)),
                                        ("virtualMemoryBytes", schema::integer_range(Some(0), None)),
                                        ("wiredMemoryBytes", schema::integer_range(Some(0), None)),
                                    ],
                                    &[],
                                ),
                            ),
                            (
                                "network",
                                schema::object(
                                    &[
                                        ("establishedConnectionCount", schema::integer()),
                                        ("openSocketCount", schema::integer()),
                                        ("receivedBytesPerSecond", schema::number()),
                                        ("sentBytesPerSecond", schema::number()),
                                    ],
                                    &[],
                                ),
                            ),
                            (
                                "process",
                                schema::object(
                                    &[
                                        ("fileDescriptorCount", schema::integer()),
                                        ("runningThreadCount", schema::integer()),
                                        ("threadCount", schema::integer()),
                                    ],
                                    &[],
                                ),
                            ),
                            ("residentMemoryBytes", schema::integer_range(Some(0), None)),
                        ],
                        &[],
                    ),
                ),
                ("note", schema::string()),
                ("selectedProcessId", schema::integer()),
                ("sessionId", schema::string()),
                ("targetSource", schema::enumeration(&["explicit_process", "application", "foreground", "unresolved"])),
            ],
            &[
                "deviceId",
                "sessionId",
                "generation",
                "capturedAt",
                "targetSource",
                "metrics",
                "diagnostics",
                "metadata",
            ],
        )),
        meta: None,
    }
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("sample_performance", run);
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    application_id: Option<String>,
    process_id: Option<i64>,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(arguments, &["deviceId", "applicationId", "processId"])?;
    let device = context.device(arguments.device_id.as_deref())?;
    let sample =
        context.client.sample_performance(&device, arguments.application_id.as_deref(), arguments.process_id).await?;
    let mut output = structured(&sample)?;
    output["capturedAt"] = reference_seconds(sample.captured_at);
    answer("Captured one Trail performance sample.", &output)
}
