//! Status metadata is independent of frame and input identity. A quiet app can
//! advance a minute without emitting a single encoded frame.
use crate::{Active, Inner, LOG, simulation};
use serde_json::{Value, json};
use std::{sync::Arc, time::Duration};
use tokio::sync::{Notify, watch};
use trail_base::TrailResult;
use trail_instance::{Feature, StatusBar, invalid_reply};
use trail_logging::LogValue;

#[derive(Clone)]
pub(super) struct Display {
    value: Option<watch::Sender<Option<StatusBar>>>,
    changed: Arc<Notify>,
}

impl Display {
    pub fn new(hello: &Value) -> Self {
        let enabled = simulation::features(hello).contains(&Feature::Clock);
        Self { value: enabled.then(|| watch::channel(None).0), changed: Arc::default() }
    }

    pub fn subscribe(&self) -> Option<watch::Receiver<Option<StatusBar>>> {
        self.value.as_ref().map(watch::Sender::subscribe)
    }

    pub fn request(&self) {
        self.changed.notify_one();
    }

    pub fn update(&self, reply: &Value) {
        if let Some(sender) = &self.value {
            let next = parse(reply);
            sender.send_if_modified(|old| {
                if *old == next {
                    return false;
                }
                *old = next;
                true
            });
        }
    }

    pub fn follow(&self, run: &Arc<Active>) {
        if self.value.is_none() {
            return;
        }
        let ended = run.ended.clone();
        let changed = self.changed.clone();
        let weak = Arc::downgrade(run);
        tokio::spawn(async move {
            loop {
                let next = {
                    let Some(run) = weak.upgrade() else {
                        return;
                    };
                    let inner = run.current.read().await;
                    let result = tokio::select! {
                        _ = ended.cancelled() => return,
                        result = refresh(&inner) => result,
                    };
                    match result {
                        Ok(next) => next,
                        Err(error) => {
                            LOG.debug(
                                "Status clock reading unavailable",
                                &[("error.code", LogValue::public(error.code))],
                            );
                            run.display.update(&Value::Null);
                            Some(Duration::from_secs(30))
                        }
                    }
                };
                tokio::select! {
                    _ = ended.cancelled() => return,
                    _ = changed.notified() => {},
                    _ = async { if let Some(delay) = next { tokio::time::sleep(delay).await; } }, if next.is_some() => {},
                }
            }
        });
    }
}

async fn refresh(inner: &Inner) -> TrailResult<Option<Duration>> {
    let snapshot = inner.exchange("regional_clock", "", json!({})).await?.value;
    inner.exchange("geometry", "", json!({})).await?;
    if snapshot["mode"] == "fixed" {
        return Ok(None);
    }
    let ms = snapshot["unix_ms"].as_u64().ok_or_else(|| invalid_reply("status_clock"))?;
    Ok(until_next_minute(ms))
}

// Running time saturates at the final millisecond of 2199. At the limit
// only a new clock setting can advance the display.
fn until_next_minute(ms: u64) -> Option<Duration> {
    const LAST_MS: u64 = 7_258_118_399_999;
    (ms / 60_000 < LAST_MS / 60_000).then(|| Duration::from_millis(60_025 - ms % 60_000))
}

fn clock(raw: &str) -> Option<String> {
    let (hour, minute) = raw.split_once(':')?;
    if !(1..=2).contains(&hour.len())
        || minute.len() != 2
        || !hour.bytes().chain(minute.bytes()).all(|b| b.is_ascii_digit())
        || hour.parse::<u8>().ok()? > 23
        || minute.parse::<u8>().ok()? > 59
    {
        return None;
    }
    Some(raw.to_owned())
}

fn parse(reply: &Value) -> Option<StatusBar> {
    let geometry = &reply["geometry"];
    let visual = &geometry["visual"];
    if visual["statusBarVisible"] != true {
        return None;
    }
    let tablet = match visual["idiom"].as_str()? {
        "pad" => true,
        "phone" => false,
        _ => return None,
    };
    let width = geometry["width"].as_f64()?;
    let height = geometry["height"].as_f64()?;
    let bar = visual["statusBarHeight"].as_f64()?;
    let safe = visual["safeArea"]["top"].as_f64()?;
    if !(200.0..=8192.0).contains(&width)
        || !(200.0..=8192.0).contains(&height)
        || (!tablet && width >= height)
        || !(18.0..=96.0).contains(&bar)
        || safe < bar - 0.5
        || safe > height / 3.0
    {
        return None;
    }
    let style = match visual["statusBarStyle"].as_str() {
        Some("light") => "light",
        Some("dark") => "dark",
        _ => "automatic",
    };
    Some(StatusBar {
        time: clock(visual["statusBarTime"].as_str()?)?,
        style,
        tablet,
        height: bar.floor() as u16,
        screen_width: width.round() as u16,
        screen_height: height.round() as u16,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn compact() -> Value {
        json!({"geometry":{"width":375, "height":667, "visual":{
            "statusBarVisible":true,"statusBarTime":"9:04","statusBarHeight":20,
            "safeArea":{"top":20},"idiom":"phone","statusBarStyle":"light"
        }}})
    }

    #[test]
    fn blank_missing_or_unsafe_status_areas_have_no_clock() {
        let original = compact();
        let bar = parse(&original).unwrap();
        assert_eq!((bar.time.as_str(), bar.height, bar.style), ("9:04", 20, "light"));
        for text in ["24:00", "7:60", "3:1", "०:59", "9:٤٤", "0:00:00", ""] {
            let mut value = original.clone();
            value["geometry"]["visual"]["statusBarTime"] = text.into();
            assert_eq!(parse(&value), None);
        }
        let mut value = original.clone();
        value["geometry"]["visual"]["statusBarVisible"] = false.into();
        assert_eq!(parse(&value), None);
        value = original.clone();
        value["geometry"]["visual"]["safeArea"]["top"] = 0.into();
        assert_eq!(parse(&value), None);
        value = original;
        value["geometry"]["width"] = 812.into();
        assert_eq!(parse(&value), None);
        value["geometry"]["visual"]["idiom"] = "pad".into();
        assert!(parse(&value).unwrap().tablet);
    }

    #[test]
    fn a_clock_on_a_still_screen_only_notifies_for_a_new_value() {
        let display = Display { value: Some(watch::channel(None).0), changed: Arc::default() };
        let mut stream = display.subscribe().unwrap();
        let mut frame = compact();
        for time in ["23:59", "00:00"] {
            frame["geometry"]["visual"]["statusBarTime"] = time.into();
            display.update(&frame);
            assert!(stream.has_changed().unwrap());
            assert_eq!(stream.borrow_and_update().as_ref().unwrap().time, time);
            display.update(&frame);
            assert!(!stream.has_changed().unwrap());
        }
        assert_eq!(until_next_minute(59_999), Some(Duration::from_millis(26)));
        assert_eq!(until_next_minute(60_000), Some(Duration::from_millis(60_025)));
        assert_eq!(until_next_minute(7_258_118_399_999), None);
        assert_eq!(until_next_minute(7_258_118_340_000), None);
    }
}
