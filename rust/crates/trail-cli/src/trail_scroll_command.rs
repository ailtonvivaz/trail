use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_client::{TrailClientErrorCode, TrailClientResult};
use trail_client_models::{
    ElementQuery, ElementQuerySource, ElementWaitCondition, ElementWaitUntil, PerceptionFormat, PerceptionRole,
    ScreenReaderExpectation, ScrollBrief, ScrollDirection, ScrollOptions, ScrollRequest,
};

use crate::environment::CommandEnvironment;
use crate::*;

arguments! {
    /// `trail scroll [value]`: scrolls until an element qualifies, or one page without a target.
    /// Same daemon operation as MCP `scroll` and `trail tap --scroll-into-view` (protocol
    /// 1.61, J3): the daemon picks the container and the direction and stops at the end of the list.
    pub struct ScrollCommand {
        value: Option<String> = Arg::argument().help("Exact accessibility ID or visible text of the element to bring in."),
        selector: ElementSelectorOptions,
        until: Option<String> = Arg::option().help("appears, actionable (default with a query) or has-text."),
        text: Option<String> = Arg::option().help("Text the element must show; only with has-text."),
        direction: String = Arg::option().help("auto (default), up, down, left or right: where the content advances.").default_value("auto"),
        within: ScrollContainerOptions,
        max_swipes: i64 = Arg::option().help("Most swipes to spend (1...50).").default_value("10"),
        timeout_ms: i64 = Arg::option().help("Total deadline in milliseconds.").default_value("30000"),
        app: Option<String> = Arg::option().help("Scroll the selected app in focus or the focused app."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
        expect_screen_reader: Option<String> = Arg::option().help("on|off: fail with screen_reader_state_mismatch, nothing run, unless the reader is in that state."),
    }
}

impl ScrollCommand {
    pub fn command() -> Command {
        Command::new("scroll")
            .about("Scroll until an element qualifies, or one page.")
            .discussion("With an element query (the VALUE argument, --id, --label, --role, --index; the same query as `trail tap`), scrolls until the element is --until appears, actionable (default) or has-text (with --text), and stops at the end of the list. Without a query it scrolls one page. --direction auto follows the target, or goes down and turns back once at the end; down shows what is below. --within-* names the container to scroll (default: the target's scrollable ancestor, else the largest on screen). Failures report the swipes spent and the last direction.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScrollContainerOptions {
        within_identifier: Option<String> = Arg::option().long("within-id").help("Container to scroll: exact accessibility identifier."),
        within_label: Option<String> = Arg::option().help("Container to scroll: exact accessibility label."),
        within_value: Option<String> = Arg::option().help("Container to scroll: exact visible text."),
        within_role: Option<String> = Arg::option().help("Container to scroll: canonical perception role."),
    }
}

impl ScrollContainerOptions {
    pub(crate) fn query(&self) -> TrailClientResult<Option<ElementQuery>> {
        if self.within_identifier.is_none()
            && self.within_label.is_none()
            && self.within_value.is_none()
            && self.within_role.is_none()
        {
            return Ok(None);
        }
        let role = match &self.within_role {
            Some(raw) => Some(
                PerceptionRole::from_raw(raw)
                    .ok_or_else(|| invalid_field(format!("Unknown perception role '{raw}'."), "withinRole"))?,
            ),
            None => None,
        };
        Ok(Some(ElementQuery::new(ElementQuerySource {
            value: self.within_value.clone(),
            label: self.within_label.clone(),
            accessibility_identifier: self.within_identifier.clone(),
            role,
            ..ElementQuerySource::default()
        })?))
    }
}

impl ScrollCommand {
    fn request(&self) -> TrailClientResult<ScrollRequest> {
        let Some(direction) = ScrollDirection::from_raw(&self.direction) else {
            return Err(invalid_field(
                format!("Unknown direction '{}'. Use auto, up, down, left or right.", self.direction),
                "direction",
            ));
        };
        let timeout = u64::try_from(self.timeout_ms)
            .ok()
            .filter(|timeout| *timeout > 0)
            .ok_or_else(|| invalid_field("The timeout must be greater than zero.", "timeoutMs"))?;
        let until = self.condition()?;
        let within = self.within.query()?;
        let expect_screen_reader = match &self.expect_screen_reader {
            None => None,
            Some(raw) => Some(ScreenReaderExpectation::from_raw(raw).ok_or_else(|| {
                invalid_field(
                    format!("Unknown screen reader expectation '{raw}'. Use on or off."),
                    "expectScreenReader",
                )
            })?),
        };
        Ok(ScrollRequest::new(ScrollOptions {
            application_id: self.app.clone(),
            until,
            direction,
            within,
            max_swipes: self.max_swipes,
            timeout_milliseconds: timeout,
            expect_screen_reader,
        })?)
    }

    /// The target, or `None` for one page. `--until` and `--text` need a target to talk about.
    fn condition(&self) -> TrailClientResult<Option<ElementWaitCondition>> {
        if self.value.is_none() && self.selector.is_empty() {
            if self.until.is_some() || self.text.is_some() {
                return Err(invalid_field(
                    "--until and --text need an element query (VALUE, --id, --label, --role or --index).",
                    "until",
                ));
            }
            return Ok(None);
        }
        let until = match self.until.as_deref() {
            Some(raw) => {
                let normalized = if raw == "has-text" { ElementWaitUntil::HasText.as_str() } else { raw };
                ElementWaitUntil::from_raw(normalized)
                    .filter(|until| *until != ElementWaitUntil::Disappears)
                    .ok_or_else(|| {
                        invalid_field(
                            format!("Unknown scroll condition '{raw}'. Use appears, actionable or has-text."),
                            "until",
                        )
                    })?
            }
            None if self.text.is_some() => ElementWaitUntil::HasText,
            None => ElementWaitUntil::Actionable,
        };
        let query = self.selector.query(self.value.as_deref())?;
        Ok(Some(ElementWaitCondition::new(query, until, self.text.clone())?))
    }

    /// The direction a lone VALUE spells. It can still name a real element, so it only matters once
    /// the lookup failed.
    fn page_direction(&self, request: &ScrollRequest) -> Option<ScrollDirection> {
        let alone = request.direction == ScrollDirection::Auto
            && self.selector.is_empty()
            && self.until.is_none()
            && self.text.is_none();
        let named = self.value.as_deref().and_then(ScrollDirection::from_raw);
        named.filter(|direction| alone && *direction != ScrollDirection::Auto)
    }
}

#[async_trait]
impl TrailRun for ScrollCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let request = self.request()?;
            let selected = select_device(self.device.as_deref(), environment)?;
            let page = self.page_direction(&request);
            let result =
                with_progress(environment, self.json, "Scrolling…", environment.scroll(&selected, request)).await;
            let result = result.map_err(|error| match page {
                Some(direction)
                    if error.code == TrailClientErrorCode::TargetNotFound
                        && error.detail_value("remediation").is_none() =>
                {
                    error.detail(
                        "remediation",
                        format!(
                            "The positional argument names an element. To scroll one page, use `trail scroll \
                             --direction {}`.",
                            direction.as_str()
                        ),
                    )
                }
                _ => error,
            })?;
            let brief = ScrollBrief::new(&result, PerceptionFormat::Compact);
            output.success("scroll", &brief, self.json, &scroll_brief_description(&result))
        }
        .await;
        output.finish("scroll", self.json, outcome)
    }
}
