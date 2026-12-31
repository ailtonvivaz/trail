use std::sync::Arc;

use trail_base::testing::FakeRuntimeClock;
use trail_base::{TrailError, TrailErrorCode};
use trail_ios_input::IosAccessibilityPerceptionMapper;

use super::*;
use crate::IosAccessibilitySurfaceAdapter;
use crate::elements::{Attributes, AxValue, RequestBudget};

const HIT: usize = usize::MAX;

fn traits(unsigned: u64) -> AxValue<usize> {
    AxValue::Number { unsigned, double: unsigned as f64, boolean: unsigned != 0, text: unsigned.to_string() }
}

#[derive(Default)]
struct Screen {
    app: Option<i32>,
    child: bool,
    tree: Vec<Attributes<usize>>,
    hit: Option<(Option<i32>, &'static str)>,
    button: Option<ScreenRect>,
    stale_frame: bool,
    probes: usize,
    fail: bool,
    traits: u64,
    switched_to: Option<i32>,
    bottom: bool,
    cancelled: bool,
    cancel_on_probe: bool,
    clock: Option<Arc<FakeRuntimeClock>>,
    probe_ns: u64,
}

impl Screen {
    fn hit_frame(&self) -> TrailResult<ScreenRect> {
        match self.button {
            Some(frame) => Ok(frame),
            None if self.bottom => ScreenRect::new(160.0, 700.0, 80.0, 44.0),
            None => ScreenRect::new(320.0, 60.0, 80.0, 44.0),
        }
    }
}

impl AccessibilityElements for Screen {
    type Element = usize;

    fn identity(&self, element: &usize) -> usize {
        *element
    }

    fn bind(&mut self, _: &usize) -> TrailResult<()> {
        Ok(())
    }

    fn attributes(&mut self, element: &usize, _: &[&'static str]) -> TrailResult<Attributes<usize>> {
        if let Some(attributes) = self.tree.get(*element) {
            return Ok(attributes.clone());
        }
        let (role, frame) = match *element {
            0 => ("AXApplication", AxValue::Rect { x: 0.0, y: 0.0, width: 400.0, height: 800.0 }),
            1 => ("AXStaticText", AxValue::Rect { x: 10.0, y: 60.0, width: 100.0, height: 30.0 }),
            HIT => {
                let ScreenRect { x, y, width, height, .. } = self.hit_frame()?;
                let y = if self.stale_frame { 0.0 } else { y };
                (self.hit.unwrap().1, AxValue::Rect { x, y, width, height })
            }
            _ => panic!("Unknown element {element}"),
        };
        let mut attributes = Attributes::from([("AXRole", AxValue::Text(role.into())), ("AXFrame", frame)]);
        if *element == 0 && self.child {
            attributes.insert("AXChildren", AxValue::Elements(vec![1]));
        }
        if *element == HIT {
            attributes.insert("AXTraits", traits(self.traits));
        }
        Ok(attributes)
    }

    fn attribute_names(&mut self, _: &usize) -> Vec<String> {
        Vec::new()
    }

    fn process_id(&mut self, element: &usize) -> Option<i32> {
        if *element == HIT { self.hit.unwrap().0 } else { self.app }
    }

    fn element_at(&mut self, (x, y): (f64, f64), _: u32) -> TrailResult<Option<usize>> {
        self.probes += 1;
        if self.fail {
            return Err(TrailError::new(TrailErrorCode::Internal, "Hit-test failed."));
        }
        self.cancelled = self.cancel_on_probe;
        if let Some(clock) = &self.clock {
            clock.advance_by(self.probe_ns);
        }
        let frame = self.hit_frame()?;
        let inside = (frame.x..frame.x + frame.width).contains(&x) && (frame.y..frame.y + frame.height).contains(&y);
        Ok((self.hit.is_some() && inside).then_some(HIT))
    }

    fn frontmost_process_id(&self) -> TrailResult<Option<i32>> {
        Ok(self.switched_to.or(self.app))
    }

    fn request_budget(&self) -> Option<RequestBudget> {
        Some(RequestBudget::new(self.clock.clone().unwrap_or_else(|| Arc::new(FakeRuntimeClock::new(0)))))
    }

    fn is_equal(&self, left: &usize, right: &usize) -> bool {
        left == right
    }

    fn hash(&self, element: &usize) -> u64 {
        *element as u64
    }

    fn request_count(&self) -> usize {
        self.probes
    }

    fn check_cancelled(&self) -> TrailResult<()> {
        if self.cancelled {
            return Err(TrailError::new(TrailErrorCode::Internal, "Cancelled."));
        }
        Ok(())
    }
}

fn read(screen: &mut Screen, budget: usize) -> TrailResult<bool> {
    let (width, height, scale, expected_nodes) = if screen.tree.is_empty() {
        (400.0, 800.0, 2.0, if screen.child { 2 } else { 1 })
    } else {
        (402.0, 874.0, 3.0, screen.tree.len())
    };
    let geometry = ScreenGeometry::new(ScreenRect::new(0.0, 0.0, width, height)?, None, scale, None, None, None)?;
    let mut captures = Captures::new(IosAccessibilityTreeView::Automation, geometry, |_, _, _| None);
    let mut traversal = Traversal::new(screen, &mut captures, geometry, budget);
    traversal.read(&0)?;
    assert_eq!(traversal.nodes.len(), expected_nodes);
    let tree = IosAccessibilitySurfaceAdapter::tree(&traversal.into_report(), geometry);
    let observation = IosAccessibilityPerceptionMapper::observation(&tree, "com.example.app")?;
    assert_eq!((observation.truncated, observation.truncation_reason), (false, None));
    Ok(observation.external_control)
}

fn grouped_screen(button: ScreenRect) -> Screen {
    // Two branches of full-screen containers. The last extends beyond the viewport.
    let children: [&[usize]; 9] = [&[1], &[2, 4], &[3], &[], &[5], &[6], &[7], &[8], &[]];
    let mut tree: Vec<_> = children
        .iter()
        .enumerate()
        .map(|(index, children)| {
            let role = if index == 0 { "AXApplication" } else { "AXGroup" };
            let (width, height) = if index == 8 { (804.0, 1748.0) } else { (402.0, 874.0) };
            Attributes::from([
                ("AXRole", AxValue::Text(role.into())),
                ("AXTraits", traits(0)),
                ("AXFrame", AxValue::Rect { x: 0.0, y: 0.0, width, height }),
                ("AXChildren", AxValue::Elements(children.to_vec())),
            ])
        })
        .collect();
    tree[0].insert("AXDescription", AxValue::Text("Example App".into()));
    Screen { app: Some(10), tree, hit: Some((Some(20), "AXButton")), button: Some(button), ..Screen::default() }
}

#[test]
fn system_sheet_checks_both_ends_of_the_title_bar_over_empty_groups() -> TrailResult<()> {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/86
    let trailing = ScreenRect::new(322.0, 62.0, 64.0, 44.0)?;
    let leading = ScreenRect::new(16.0, 62.0, 44.0, 44.0)?;
    for (button, probes) in [(trailing, 3), (leading, 4)] {
        let mut screen = grouped_screen(button);
        assert!(read(&mut screen, 6)?);
        // Two existing centre checks for web content, then only the necessary title-bar hits.
        assert_eq!(screen.probes, probes);
    }
    Ok(())
}

#[test]
fn system_sheet_skips_title_bar_probes_when_a_nested_group_has_content() -> TrailResult<()> {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/86
    for (key, value) in [
        ("AXDescription", AxValue::Text("Details".into())),
        ("AXIdentifier", AxValue::Text("details".into())),
        ("AXTraits", traits(IosAccessibilityRoles::KEYBOARD_KEY_TRAIT_BIT)),
        ("AXRole", AxValue::Text("AXButton".into())),
        ("AXFrame", AxValue::Rect { x: 0.0, y: 0.0, width: 402.0, height: 873.0 }),
    ] {
        let mut screen = grouped_screen(ScreenRect::new(322.0, 62.0, 64.0, 44.0)?);
        screen.tree[7].insert(key, value);
        assert!(!read(&mut screen, 6)?);
        assert_eq!(screen.probes, 2);
    }
    Ok(())
}

#[test]
fn system_sheet_empty_groups_share_one_probe_budget_and_require_a_foreign_button() -> TrailResult<()> {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/86
    for (pid, budget) in [(10, 10), (20, 2)] {
        let mut screen = grouped_screen(ScreenRect::new(322.0, 62.0, 64.0, 44.0)?);
        screen.hit = Some((Some(pid), "AXButton"));
        assert!(!read(&mut screen, budget)?);
        assert_eq!(screen.probes, budget.min(6));
    }
    Ok(())
}

#[test]
fn system_sheet_reports_only_a_foreign_control_even_after_empty_hits() -> TrailResult<()> {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/86
    let mut screen = Screen { app: Some(10), hit: Some((Some(20), "AXButton")), bottom: true, ..Screen::default() };
    assert!(read(&mut screen, 4)?);
    assert_eq!(screen.probes, 4);
    Ok(())
}

#[test]
fn system_sheet_ignores_keyboard_buttons_and_a_new_foreground_app() -> TrailResult<()> {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/86
    for (traits, switched_to) in [(IosAccessibilityRoles::KEYBOARD_KEY_TRAIT_BIT, None), (0, Some(20)), (0, Some(30))] {
        let mut screen = Screen {
            app: Some(10),
            hit: Some((Some(20), "AXButton")),
            bottom: true,
            traits,
            switched_to,
            ..Screen::default()
        };
        assert!(!read(&mut screen, 4)?);
    }
    Ok(())
}

#[test]
fn system_sheet_empty_replies_share_one_deadline_and_preserve_the_root() -> TrailResult<()> {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/86
    for (probe_ns, expected_probes) in [(100_000_000, 1), (50_000_000, 2)] {
        let mut screen =
            Screen { app: Some(10), clock: Some(Arc::new(FakeRuntimeClock::new(17))), probe_ns, ..Screen::default() };
        assert!(!read(&mut screen, 4)?);
        assert_eq!(screen.probes, expected_probes);
    }
    Ok(())
}

#[test]
fn system_sheet_cancellation_during_an_empty_reply_stops_the_read() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/86
    let mut screen = Screen { app: Some(10), cancel_on_probe: true, ..Screen::default() };
    assert_eq!(read(&mut screen, 4).unwrap_err().code, TrailErrorCode::Internal);
    assert_eq!(screen.probes, 1);
}

#[test]
fn system_sheet_requires_a_control_from_a_known_other_process() -> TrailResult<()> {
    for (app, hit) in [
        (Some(10), None),
        (Some(10), Some((Some(10), "AXButton"))),
        (Some(10), Some((None, "AXButton"))),
        (None, Some((Some(20), "AXButton"))),
        (Some(10), Some((Some(0), "AXButton"))),
        (Some(10), Some((Some(20), "AXStatusBar"))),
        (Some(10), Some((Some(20), "AXApplication"))),
        (Some(10), Some((Some(20), "AXWebArea"))),
    ] {
        let mut screen = Screen { app, hit, ..Screen::default() };
        assert!(!read(&mut screen, 4)?);
    }
    let mut stale = Screen { app: Some(10), hit: Some((Some(20), "AXButton")), stale_frame: true, ..Screen::default() };
    assert!(!read(&mut stale, 4)?);
    Ok(())
}

#[test]
fn system_sheet_probes_are_optional_and_only_for_empty_applications() -> TrailResult<()> {
    let mut screen = Screen { app: Some(10), hit: Some((Some(20), "AXButton")), child: true, ..Screen::default() };
    assert!(!read(&mut screen, 4)?);
    assert_eq!(screen.probes, 0);
    screen.child = false;
    assert!(!read(&mut screen, 0)?);
    assert_eq!(screen.probes, 0);
    screen.fail = true;
    assert!(!read(&mut screen, 1)?);
    assert_eq!(screen.probes, 1);
    Ok(())
}
