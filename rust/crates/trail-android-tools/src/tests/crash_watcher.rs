use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use base64::Engine as _;
use trail_android::command::{AndroidCommand, CommandError, CommandResult, CommandRunner, CommandTermination};
use trail_android::{AndroidLogFollowing, AndroidLogLineSource, AndroidLogSourceClosing, AndroidLogSourceEvent};
use trail_base::testing::FakeRuntimeClock;
use trail_base::{
    Buffering, DeviceId, DeviceNamespace, ThrowingEventSender, TrailError, TrailResult, throwing_event_stream,
};
use trail_diagnostics::{CrashEvidence, CrashEvidenceProvider, CrashWatchTarget};

use super::support::{AVD, FakeAdb, provider};

/// A device whose dropbox prints its entries in the zone the device has now, as Android does.
struct TravellingAdb {
    device: Arc<FakeAdb>,
    state: Mutex<Dropbox>,
}

struct Dropbox {
    zone: &'static str,
    /// The pid of each crash and when dropbox prints it.
    entries: Vec<(i32, &'static str)>,
}

impl CommandRunner for TravellingAdb {
    async fn run(&self, command: AndroidCommand, timeout: Duration) -> Result<CommandResult, CommandError> {
        let script = command.arguments.last().map_or("", String::as_str);
        let standard_output = {
            let dropbox = self.state.lock().unwrap();
            if script.contains("dumpsys dropbox") {
                let dumps = dropbox.entries.iter().map(|(pid, time)| {
                    let body = format!("Process: com.example.app\nPID: {pid}\n\njava.lang.IllegalStateException: x\n");
                    let separator = crate::AndroidDropboxParser::SEPARATOR;
                    let dump = format!("{separator}\n{time} data_app_crash (text, {} bytes)\n{body}", body.len());
                    format!("TAG data_app_crash\n{}\n", base64::engine::general_purpose::STANDARD.encode(dump))
                });
                Some(format!("{}\n{}", dropbox.zone, dumps.collect::<String>()))
            } else if script.starts_with("date +%s") {
                Some(format!("1000.500\n{}\n", dropbox.zone))
            } else {
                None
            }
        };
        match standard_output {
            Some(standard_output) => Ok(CommandResult {
                termination: CommandTermination::Exited(0),
                standard_output,
                standard_error: String::new(),
            }),
            None => self.device.run(command, timeout).await,
        }
    }
}

/// A log the test writes to.
#[derive(Default)]
struct OpenLog(Mutex<Option<ThrowingEventSender<AndroidLogSourceEvent, TrailError>>>);

struct NoClose;

#[async_trait]
impl AndroidLogSourceClosing for NoClose {
    async fn close(&self) {}
}

#[async_trait]
impl AndroidLogFollowing for OpenLog {
    async fn open(
        &self,
        _command: AndroidCommand,
        _maximum_line_bytes: usize,
        _buffer_capacity: usize,
    ) -> TrailResult<AndroidLogLineSource> {
        let (sender, events) = throwing_event_stream::<_, TrailError>(Buffering::Unbounded);
        *self.0.lock().unwrap() = Some(sender);
        Ok(AndroidLogLineSource::new(events, Arc::new(NoClose)))
    }
}

#[tokio::test]
async fn a_crash_from_before_a_change_of_time_zone_is_not_reported_again() {
    let adb = Arc::new(TravellingAdb {
        device: FakeAdb::new(),
        state: Mutex::new(Dropbox { zone: "-0300", entries: vec![(1, "2026-11-07 02:00:31")] }),
    });
    let log = Arc::new(OpenLog::default());
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let mut provider = provider(FakeAdb::new());
    provider.command_runner = adb.clone();
    provider.log_follower = log.clone();
    provider.clock = clock.clone();
    let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, AVD).unwrap();
    let mut watch = provider.watch(&CrashWatchTarget::<()>::new(device_id, Vec::new(), None)).await.unwrap();

    *adb.state.lock().unwrap() =
        Dropbox { zone: "+0900", entries: vec![(1, "2026-11-07 14:00:31"), (2, "2026-11-07 14:10:00")] };
    let line = "11-07 14:10:00.000  123  456 I ActivityManager: Process com.example.app (pid 2) has died: fg  TOP";
    log.0.lock().unwrap().as_ref().unwrap().send(AndroidLogSourceEvent::Line(line.to_owned()));
    clock.advance_to_sleep_until(Duration::from_secs(2).as_nanos() as u64).await;

    let report = loop {
        if let CrashEvidence::SystemReport(report, _) = watch.events.next().await.unwrap().unwrap() {
            break report;
        }
    };
    assert_eq!(report.pid, Some(2));
}
