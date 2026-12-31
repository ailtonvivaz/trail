use super::*;
use crate::elements::{Attributes, AxValue};
use trail_base::{TrailError, TrailErrorCode};

#[derive(Default)]
struct Screen {
    app: Option<i32>,
    child: bool,
    hit: Option<(Option<i32>, &'static str)>,
    stale_frame: bool,
    probes: usize,
    fail: bool,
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
        let (role, frame) = match *element {
            0 => ("AXApplication", AxValue::Rect { x: 0.0, y: 0.0, width: 400.0, height: 800.0 }),
            1 => ("AXStaticText", AxValue::Rect { x: 10.0, y: 60.0, width: 100.0, height: 30.0 }),
            _ => {
                let y = if self.stale_frame { 0.0 } else { 60.0 };
                (self.hit.unwrap().1, AxValue::Rect { x: 320.0, y, width: 80.0, height: 44.0 })
            }
        };
        let mut attributes = Attributes::from([("AXRole", AxValue::Text(role.into())), ("AXFrame", frame)]);
        if *element == 0 && self.child {
            attributes.insert("AXChildren", AxValue::Elements(vec![1]));
        }
        Ok(attributes)
    }

    fn attribute_names(&mut self, _: &usize) -> Vec<String> {
        Vec::new()
    }

    fn process_id(&mut self, element: &usize) -> Option<i32> {
        if *element == 2 { self.hit.unwrap().0 } else { self.app }
    }

    fn element_at(&mut self, (x, y): (f64, f64), _: u32) -> TrailResult<Option<usize>> {
        self.probes += 1;
        if self.fail {
            return Err(TrailError::new(TrailErrorCode::Internal, "Hit-test failed."));
        }
        Ok((self.hit.is_some() && (320.0..400.0).contains(&x) && (60.0..104.0).contains(&y)).then_some(2))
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
        Ok(())
    }
}

fn read(screen: &mut Screen, budget: usize) -> TrailResult<Option<&'static str>> {
    let geometry = ScreenGeometry::new(ScreenRect::new(0.0, 0.0, 400.0, 800.0)?, None, 2.0, None, None, None)?;
    let mut captures = Captures::new(IosAccessibilityTreeView::Automation, geometry, |_, _, _| None);
    let expected_nodes = if screen.child { 2 } else { 1 };
    let mut traversal = Traversal::new(screen, &mut captures, geometry, budget);
    traversal.read(&0)?;
    assert_eq!(traversal.nodes.len(), expected_nodes);
    Ok(traversal.truncation)
}

#[test]
fn system_sheet_over_an_empty_application_explains_how_to_see_the_controls() -> TrailResult<()> {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/86
    let mut screen = Screen { app: Some(10), hit: Some((Some(20), "AXButton")), ..Screen::default() };
    assert_eq!(
        read(&mut screen, 4)?,
        Some(
            "Another process is showing a sheet over the app. Trail cannot read its controls. \
             Use take_screenshot or trail screen image screen.png, then tap by point."
        )
    );
    Ok(())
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
        assert_eq!(read(&mut screen, 4)?, None);
    }
    let mut stale = Screen { app: Some(10), hit: Some((Some(20), "AXButton")), stale_frame: true, ..Screen::default() };
    assert_eq!(read(&mut stale, 4)?, None);
    Ok(())
}

#[test]
fn system_sheet_probes_are_optional_and_only_for_empty_applications() -> TrailResult<()> {
    let mut screen = Screen { app: Some(10), hit: Some((Some(20), "AXButton")), child: true, ..Screen::default() };
    assert_eq!(read(&mut screen, 4)?, None);
    assert_eq!(screen.probes, 0);
    screen.child = false;
    assert_eq!(read(&mut screen, 0)?, None);
    assert_eq!(screen.probes, 0);
    screen.fail = true;
    assert_eq!(read(&mut screen, 1)?, None);
    assert_eq!(screen.probes, 1);
    Ok(())
}
