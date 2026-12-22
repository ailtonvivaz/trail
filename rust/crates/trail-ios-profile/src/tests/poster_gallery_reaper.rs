use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use super::support::*;
use crate::{LaunchdSimGuestProcess, PosterGalleryReaper};

const POINT: &str = PosterGalleryReaper::EXTENSION_POINT;
const LOCK: &str = PosterGalleryReaper::LOCK_SCREEN_ROLE;

struct World {
    root: tempfile::TempDir,
}

impl World {
    fn new() -> Self {
        let world = Self { root: tempfile::tempdir().unwrap() };
        std::fs::create_dir_all(world.data()).unwrap();
        world
    }

    fn data(&self) -> PathBuf {
        self.root.path().join("data")
    }

    /// An `.appex` with the Info.plist shape the runtime ships; returns its executable path.
    fn appex(&self, name: &str, id: &str, point: &str) -> String {
        let bundle = self.root.path().join(format!("{name}.appex"));
        let info = dictionary([
            ("CFBundleIdentifier", id.into()),
            ("EXAppExtensionAttributes", dictionary([("EXExtensionPointIdentifier", point.into())])),
        ]);
        write_plist(&bundle.join("Info.plist"), info);
        bundle.join(name).to_string_lossy().into_owned()
    }

    /// PosterBoard's database with just the two tables the reaper reads.
    fn poster_database(&self, rows: &[(&str, &str, &str)]) {
        let folder = self.data().join("Library/Application Support/PRBPosterExtensionDataStore/61");
        std::fs::create_dir_all(&folder).unwrap();
        let connection =
            rusqlite::Connection::open(folder.join("PBFPosterExtensionDataStoreSQLiteDatabase.sqlite3")).unwrap();
        let mut sql = "CREATE TABLE poster (posterId INTEGER PRIMARY KEY, UUID TEXT, providerId TEXT);
            CREATE TABLE posterRoleMembership (posterUUID TEXT, roleId TEXT, roleSortKey INTEGER);"
            .to_owned();
        for (uuid, provider, role) in rows {
            sql += &format!("INSERT INTO poster (UUID, providerId) VALUES ('{uuid}', '{provider}');");
            sql += &format!("INSERT INTO posterRoleMembership VALUES ('{uuid}', '{role}', 1);");
        }
        connection.execute_batch(&sql).unwrap();
    }

    fn reaper(&self, running: Vec<(i32, String)>) -> (PosterGalleryReaper, Arc<Mutex<Vec<i32>>>) {
        let terminated = Arc::new(Mutex::new(Vec::new()));
        let seen = terminated.clone();
        let data = self.data();
        let reaper = PosterGalleryReaper::new(
            Arc::new(move |_| data.clone()),
            Arc::new(move |_| Some(running.iter().map(|(pid, path)| process(*pid, path)).collect())),
            Arc::new(move |process| {
                seen.lock().unwrap().push(process.pid);
                true
            }),
        );
        (reaper, terminated)
    }
}

fn process(pid: i32, path: &str) -> LaunchdSimGuestProcess {
    LaunchdSimGuestProcess { pid, executable_path: path.to_owned() }
}

#[test]
fn only_gallery_posters_are_victims() {
    let world = World::new();
    let processes = [
        process(10, &world.appex("MercuryPosterExtension", "com.apple.MercuryPoster", POINT)),
        process(11, &world.appex("PridePosterExtension", "com.apple.PridePoster", POINT)),
        process(12, &world.appex("WeatherPoster", "com.apple.WeatherPoster", POINT)),
        process(13, &world.appex("NewsWidget", "com.apple.news.widget", "com.apple.widgetkit-extension")),
        process(14, "/System/Library/CoreServices/SpringBoard.app/SpringBoard"),
    ];
    let keep = set(&["com.apple.MercuryPoster"]);

    let victims = PosterGalleryReaper::victims(&processes, &keep, PosterGalleryReaper::poster_provider);

    let pids: Vec<_> = victims.iter().map(|victim| victim.process.pid).collect();
    assert_eq!(pids, [11, 12]);
    let ids: Vec<_> = victims.iter().map(|victim| victim.bundle_id.as_str()).collect();
    assert_eq!(ids, ["com.apple.PridePoster", "com.apple.WeatherPoster"]);
}

#[test]
fn the_lock_screens_providers_come_from_posterboards_database() {
    let world = World::new();
    world.poster_database(&[
        ("A", "com.apple.MercuryPoster", LOCK),
        ("B", "com.apple.ClockPoster", "PRPosterRoleAmbient"),
    ]);

    assert_eq!(
        PosterGalleryReaper::lock_screen_providers(&world.data()),
        Some(set(&["com.apple.MercuryPoster"]))
    );
}

#[test]
fn without_a_readable_database_nothing_is_terminated() {
    let world = World::new();
    let pride = world.appex("PridePosterExtension", "com.apple.PridePoster", POINT);
    let (reaper, terminated) = world.reaper(vec![(11, pride)]);

    assert!(reaper.reap("SIM").is_empty());
    assert!(terminated.lock().unwrap().is_empty());
}

#[test]
fn a_lock_screen_with_no_poster_terminates_nothing() {
    let world = World::new();
    world.poster_database(&[("B", "com.apple.ClockPoster", "PRPosterRoleAmbient")]);
    let pride = world.appex("PridePosterExtension", "com.apple.PridePoster", POINT);
    let (reaper, terminated) = world.reaper(vec![(11, pride)]);

    assert!(reaper.reap("SIM").is_empty());
    assert!(terminated.lock().unwrap().is_empty());
}

#[test]
fn a_booted_device_has_its_gallery_posters_terminated() {
    let world = World::new();
    world.poster_database(&[("A", "com.apple.MercuryPoster", LOCK)]);
    let mercury = world.appex("MercuryPosterExtension", "com.apple.MercuryPoster", POINT);
    let pride = world.appex("PridePosterExtension", "com.apple.PridePoster", POINT);
    let (reaper, terminated) = world.reaper(vec![(10, mercury), (11, pride)]);

    assert_eq!(reaper.reap("SIM"), strings(&["com.apple.PridePoster"]));
    assert_eq!(*terminated.lock().unwrap(), [11]);
}
