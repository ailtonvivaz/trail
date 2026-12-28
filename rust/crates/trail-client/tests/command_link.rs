//! The managed command link and the stable executable path, with a temporary folder as the home.
#![cfg(unix)]

use std::collections::HashMap;
use std::os::unix::fs::{PermissionsExt as _, symlink};
use std::path::{Path, PathBuf};

use trail_client::installation::{
    TrailCommandLink, TrailCommandLinkAction, TrailCommandLinkError, TrailCommandLinkState,
    TrailCommandLinkStatusState, TrailStableExecutable, resolve_command_executable,
};

fn make_executable(path: &Path) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, "#!/bin/sh\n").unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
}

fn environment(pairs: &[(&str, &str)]) -> HashMap<String, String> {
    pairs.iter().map(|(key, value)| ((*key).to_owned(), (*value).to_owned())).collect()
}

const DIRECTORY: &str = TrailCommandLink::DIRECTORY_ENVIRONMENT_KEY;

/// A temporary home with a "this" installation and helpers to build the other states.
struct Sandbox {
    _folder: tempfile::TempDir,
    root: PathBuf,
    link_directory: PathBuf,
    app_executable: PathBuf,
}

impl Sandbox {
    fn new() -> Self {
        let folder = tempfile::tempdir().unwrap();
        let root = folder.path().canonicalize().unwrap();
        let link_directory = root.join("bin");
        let app_executable = root.join("Trail.app/Contents/MacOS/trail");
        std::fs::create_dir_all(&link_directory).unwrap();
        make_executable(&app_executable);
        Self { _folder: folder, root, link_directory, app_executable }
    }

    fn environment(&self, path: Option<&str>) -> HashMap<String, String> {
        let default = format!("{}:/usr/bin", self.link_directory.display());
        environment(&[(DIRECTORY, &self.link_directory.to_string_lossy()), ("PATH", path.unwrap_or(&default))])
    }

    fn link(&self) -> TrailCommandLink {
        self.link_from(&self.app_executable, false, None)
    }

    fn link_from(&self, executable: &Path, development: bool, path: Option<&str>) -> TrailCommandLink {
        TrailCommandLink::new(&self.root, self.environment(path), development, Some(executable))
    }

    fn location(&self) -> PathBuf {
        self.link_directory.join("trail")
    }

    fn point_at(&self, target: &Path) {
        symlink(target, self.location()).unwrap();
    }

    fn destination(&self) -> PathBuf {
        std::fs::read_link(self.location()).unwrap()
    }
}

fn another(target: &Path, exists: bool) -> TrailCommandLinkState {
    TrailCommandLinkState::PointsToAnotherTrail { target: target.to_string_lossy().into_owned(), exists }
}

#[test]
fn another_program_named_like_the_command_is_not_trails() {
    let sandbox = Sandbox::new();
    let tool = sandbox.root.join("legacy/bin/trail");
    make_executable(&tool);
    sandbox.point_at(&tool);
    assert!(matches!(sandbox.link().state(), TrailCommandLinkState::NotTrails(_)));
    assert!(sandbox.link().install(true).is_err());

    // Gone: still not Trail's, so the start-up repair leaves it alone.
    std::fs::remove_file(&tool).unwrap();
    assert!(matches!(sandbox.link().state(), TrailCommandLinkState::NotTrails(_)));
    assert!(!sandbox.link().repair_if_broken());
    assert_eq!(sandbox.destination(), tool);

    // With Trail's daemon beside it, a standalone install counts as another Trail.
    make_executable(&tool);
    make_executable(&tool.with_file_name("traild"));
    assert_eq!(sandbox.link().state(), another(&tool, true));
}

#[test]
fn a_broken_link_into_another_app_is_refused_and_left_intact() {
    let sandbox = Sandbox::new();
    let foreign = sandbox.root.join("Example.app/Contents/MacOS/trail");
    sandbox.point_at(&foreign);

    assert!(matches!(sandbox.link().state(), TrailCommandLinkState::NotTrails(_)));
    assert!(!sandbox.link().repair_if_broken());
    assert!(sandbox.link().install(false).is_err());
    assert!(sandbox.link().install(true).is_err());
    assert!(sandbox.link().remove().is_err());
    assert_eq!(sandbox.destination(), foreign);
}

#[test]
fn a_broken_link_into_a_renamed_trail_app_is_repaired() {
    let sandbox = Sandbox::new();
    sandbox.point_at(&sandbox.root.join("Trail 2.app/Contents/MacOS/trail"));
    assert!(sandbox.link().repair_if_broken());
    assert_eq!(sandbox.link().state(), TrailCommandLinkState::PointsHere);
}

#[test]
fn a_broken_link_into_a_homebrew_install_is_repaired() {
    let sandbox = Sandbox::new();
    let cellar = sandbox.root.join("Cellar/trail/1.0.0/libexec/trail");
    sandbox.point_at(&cellar);
    assert_eq!(sandbox.link().state(), another(&cellar, false));
    assert!(sandbox.link().repair_if_broken());
    assert_eq!(sandbox.link().state(), TrailCommandLinkState::PointsHere);
}

#[test]
fn a_mounted_disk_image_is_refused() {
    let sandbox = Sandbox::new();
    let mounted = Path::new("/Volumes/Trail/Trail.app/Contents/MacOS/trail");
    assert!(TrailCommandLink::is_translocated(mounted));
    assert!(sandbox.link_from(mounted, false, None).install(false).is_err());
}

#[test]
fn an_empty_folder_reads_as_absent() {
    assert_eq!(Sandbox::new().link().state(), TrailCommandLinkState::Absent);
}

#[test]
fn install_then_points_here_and_is_idempotent() {
    let sandbox = Sandbox::new();
    assert_eq!(sandbox.link().install(false), Ok(TrailCommandLinkState::PointsHere));
    assert_eq!(sandbox.link().install(false), Ok(TrailCommandLinkState::PointsHere));
    assert_eq!(sandbox.destination(), sandbox.app_executable);
}

#[test]
fn another_live_trail_needs_replace() {
    let sandbox = Sandbox::new();
    let other = sandbox.root.join("Other/Trail.app/Contents/MacOS/trail");
    make_executable(&other);
    sandbox.point_at(&other);

    let refused = Err(TrailCommandLinkError::AnotherTrail { target: other.to_string_lossy().into_owned() });
    assert_eq!(sandbox.link().state(), another(&other, true));
    assert_eq!(sandbox.link().install(false), refused);
    assert_eq!(sandbox.link().remove(), refused);
    assert_eq!(sandbox.link().install(true), Ok(TrailCommandLinkState::PointsHere));
}

#[test]
fn a_removed_other_trail_is_repaired_and_removable() {
    let sandbox = Sandbox::new();
    let gone = sandbox.root.join("Gone/Trail.app/Contents/MacOS/trail");
    sandbox.point_at(&gone);
    assert_eq!(sandbox.link().state(), another(&gone, false));

    assert!(sandbox.link().repair_if_broken());
    assert_eq!(sandbox.link().state(), TrailCommandLinkState::PointsHere);

    std::fs::remove_file(sandbox.location()).unwrap();
    sandbox.point_at(&gone);
    assert_eq!(sandbox.link().remove(), Ok(TrailCommandLinkState::Absent));
}

#[test]
fn repair_never_creates_an_absent_link_nor_touches_others() {
    let sandbox = Sandbox::new();
    assert!(!sandbox.link().repair_if_broken());
    assert_eq!(sandbox.link().state(), TrailCommandLinkState::Absent);

    let other = sandbox.root.join("Other/Trail.app/Contents/MacOS/trail");
    make_executable(&other);
    sandbox.point_at(&other);
    assert!(!sandbox.link().repair_if_broken());
    assert_eq!(sandbox.link().state(), another(&other, true));
}

#[test]
fn repair_once_per_process_runs_only_once() {
    let sandbox = Sandbox::new();
    let gone = sandbox.root.join("Gone/Trail.app/Contents/MacOS/trail");
    sandbox.point_at(&gone);
    TrailCommandLink::repair_once_per_process(|| sandbox.link());
    // A second attempt on a re-broken link changes nothing.
    std::fs::remove_file(sandbox.location()).unwrap();
    sandbox.point_at(&gone);
    TrailCommandLink::repair_once_per_process(|| sandbox.link());
    assert_eq!(sandbox.link().state(), another(&gone, false));
}

#[test]
fn a_regular_file_is_never_touched() {
    let sandbox = Sandbox::new();
    std::fs::write(sandbox.location(), "mine").unwrap();
    let refused = Err(TrailCommandLinkError::NotTrails("a regular file".to_owned()));
    assert_eq!(sandbox.link().state(), TrailCommandLinkState::NotTrails("a regular file".to_owned()));
    assert_eq!(sandbox.link().install(true), refused);
    assert_eq!(sandbox.link().remove(), refused);
    assert_eq!(std::fs::read_to_string(sandbox.location()).unwrap(), "mine");
    assert_eq!(sandbox.link().status(None).message.as_deref(), Some("Not Trail's: a regular file."));
}

#[test]
fn a_link_to_another_program_is_never_touched() {
    let sandbox = Sandbox::new();
    let program = sandbox.root.join("usr/bin/node");
    make_executable(&program);
    sandbox.point_at(&program);
    let what = format!("a link to {}", program.display());
    let refused = Err(TrailCommandLinkError::NotTrails(what.clone()));
    assert_eq!(sandbox.link().state(), TrailCommandLinkState::NotTrails(what));
    assert_eq!(sandbox.link().install(true), refused);
    assert_eq!(sandbox.link().remove(), refused);
    assert!(!sandbox.link().repair_if_broken());
}

#[test]
fn the_path_is_read_with_and_without_the_folder() {
    let sandbox = Sandbox::new();
    let on = |path: &str| sandbox.link_from(&sandbox.app_executable, false, Some(path));
    assert!(sandbox.link().directory_is_on_path());
    assert!(!on("/usr/bin:/bin").directory_is_on_path());
    assert!(!on("").directory_is_on_path());

    sandbox.link().install(false).unwrap();
    assert_eq!(sandbox.link().first_on_path(), Some(sandbox.location()));
    assert_eq!(on("/nonexistent").first_on_path(), None);
}

#[test]
fn the_inventory_groups_aliases_but_keeps_independent_copies_of_the_same_version() {
    let sandbox = Sandbox::new();
    let second = sandbox.root.join("Other/Trail.app/Contents/MacOS/trail");
    let formula = sandbox.root.join("Cellar/trail/1.2.3/libexec/trail");
    let manual = sandbox.root.join("manual/trail");
    for command in [&second, &formula, &manual, &manual.with_file_name("traild")] {
        make_executable(command);
    }
    for command in [&sandbox.app_executable, &second] {
        std::fs::write(
            command.parent().unwrap().parent().unwrap().join("Info.plist"),
            r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>CFBundleShortVersionString</key><string>1.2.3</string></dict></plist>"#,
        )
        .unwrap();
    }
    sandbox.point_at(&sandbox.app_executable);
    let alias = sandbox.root.join("prefix/bin/trail");
    std::fs::create_dir_all(alias.parent().unwrap()).unwrap();
    symlink(&sandbox.app_executable, &alias).unwrap();
    let managed = sandbox.location();
    let path = std::env::join_paths(
        [&formula, &managed, &alias, &managed, &second, &manual].map(|command| command.parent().unwrap()),
    )
    .unwrap();
    let link = sandbox.link_from(&sandbox.app_executable, false, path.to_str());
    let report = link.report(None);
    assert_eq!(report.first_on_path.as_deref(), formula.to_str());
    let copies = &report.inventory.installations;
    assert_eq!(copies.len(), 4);
    assert_eq!(copies[0].source, "app");
    assert!(copies[0].current);
    assert!(!copies[0].first_on_path);
    assert_eq!(copies[0].path_commands, [managed.to_str().unwrap(), alias.to_str().unwrap()]);
    assert_eq!(copies[1].source, "homebrew");
    assert_eq!(copies[1].version.as_deref(), Some("1.2.3"));
    assert!(copies[1].first_on_path);
    assert_eq!(copies[2].source, "app");
    assert_eq!(copies[2].version.as_deref(), Some("1.2.3"));
    assert_eq!(copies[2].version, copies[0].version);
    assert_ne!(copies[2].command, copies[0].command);
    assert_eq!(copies[3].source, "standalone");
    assert!(report.inventory.warnings[0].contains("another Trail installation"));
    assert_eq!(sandbox.destination(), sandbox.app_executable);
}

#[test]
fn a_foreign_command_can_shadow_trail_without_being_run_or_claimed() {
    let sandbox = Sandbox::new();
    let foreign = sandbox.root.join("foreign/trail");
    let marker = sandbox.root.join("ran");
    make_executable(&foreign);
    std::fs::write(&foreign, format!("#!/bin/sh\ntouch '{}'\n", marker.display())).unwrap();
    sandbox.point_at(&sandbox.app_executable);
    let path = std::env::join_paths([foreign.parent().unwrap(), &sandbox.link_directory]).unwrap();
    for development in [false, true] {
        let report = sandbox.link_from(&sandbox.app_executable, development, path.to_str()).report(None);
        assert_eq!(report.first_on_path.as_deref(), foreign.to_str());
        assert_eq!(report.inventory.installations.len(), 1);
        assert!(!report.inventory.installations[0].first_on_path);
        assert_eq!(report.inventory.warnings.is_empty(), development);
        assert!(!marker.exists());
    }
}

#[test]
fn an_explicit_homebrew_prefix_is_visible_even_outside_path() {
    let sandbox = Sandbox::new();
    let prefix = sandbox.root.join("custom brew");
    let formula = prefix.join("Cellar/trail/1.2.3/libexec/trail");
    make_executable(&formula);
    std::fs::create_dir_all(prefix.join("bin")).unwrap();
    symlink(&formula, prefix.join("bin/trail")).unwrap();
    let mut link = sandbox.link_from(&sandbox.app_executable, false, Some(""));
    link.environment.insert("HOMEBREW_PREFIX".to_owned(), prefix.to_string_lossy().into_owned());
    let report = link.report(None);
    assert_eq!(report.first_on_path, None);
    assert_eq!(report.path_hint, None);
    assert_eq!(report.inventory.installations.len(), 2);
    let brew = &report.inventory.installations[1];
    assert_eq!(brew.source, "homebrew");
    assert_eq!(brew.command, formula.to_string_lossy());
    assert!(brew.path_commands.is_empty());
    assert!(!brew.first_on_path);
    assert!(!sandbox.location().exists());
}

#[test]
fn a_translocated_app_is_refused() {
    let sandbox = Sandbox::new();
    let translocated = sandbox.root.join("AppTranslocation/ABC/d/Trail.app/Contents/MacOS/trail");
    make_executable(&translocated);
    assert_eq!(sandbox.link_from(&translocated, false, None).install(false), Err(TrailCommandLinkError::Translocated));
    assert_eq!(sandbox.link().state(), TrailCommandLinkState::Absent);
}

#[test]
fn a_development_build_needs_the_folder_override() {
    let sandbox = Sandbox::new();
    let bare = TrailCommandLink::new(&sandbox.root, HashMap::new(), true, Some(&sandbox.app_executable));
    assert_eq!(bare.location(), None);
    assert_eq!(bare.install(false), Err(TrailCommandLinkError::DevelopmentBuild));
    assert_eq!(bare.remove(), Err(TrailCommandLinkError::DevelopmentBuild));
    assert!(!bare.repair_if_broken());
    assert!(!sandbox.root.join(".local").exists());

    let overridden = sandbox.link_from(&sandbox.app_executable, true, None);
    assert_eq!(overridden.install(false), Ok(TrailCommandLinkState::PointsHere));
}

#[test]
fn release_defaults_to_dot_local_bin_in_the_home() {
    let sandbox = Sandbox::new();
    let release = TrailCommandLink::new(&sandbox.root, HashMap::new(), false, Some(&sandbox.app_executable));
    assert_eq!(release.location(), Some(sandbox.root.join(".local/bin/trail")));
    assert_eq!(release.install(false), Ok(TrailCommandLinkState::PointsHere));
    assert_eq!(release.remove(), Ok(TrailCommandLinkState::Absent));
}

#[test]
fn replace_is_atomic_and_leaves_no_temporary_link() {
    let sandbox = Sandbox::new();
    let other = sandbox.root.join("Other/Trail.app/Contents/MacOS/trail");
    make_executable(&other);
    sandbox.point_at(&other);
    sandbox.link().install(true).unwrap();
    let names: Vec<_> =
        std::fs::read_dir(&sandbox.link_directory).unwrap().map(|entry| entry.unwrap().file_name()).collect();
    assert_eq!(names, ["trail"]);
}

#[test]
fn a_link_pointing_here_is_removed() {
    let sandbox = Sandbox::new();
    sandbox.link().install(false).unwrap();
    assert_eq!(sandbox.link().remove(), Ok(TrailCommandLinkState::Absent));
    assert_eq!(sandbox.link().remove(), Ok(TrailCommandLinkState::Absent));
}

#[test]
fn the_target_version_comes_from_the_bundle() {
    let sandbox = Sandbox::new();
    std::fs::write(
        sandbox.root.join("Trail.app/Contents/Info.plist"),
        r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>CFBundleShortVersionString</key><string>1.2.3</string></dict></plist>"#,
    )
    .unwrap();
    assert_eq!(TrailCommandLink::version_of_target(&sandbox.app_executable).as_deref(), Some("1.2.3"));
    assert_eq!(TrailCommandLink::version_of_target(&sandbox.root.join("elsewhere")), None);
}

#[test]
fn the_link_target_is_the_installation_command_not_the_process_binary() {
    let folder = Path::new("/Applications/Trail.app/Contents/MacOS");
    let command = folder.join("trail");
    let from_app = resolve_command_executable(Some(&folder.join("TrailDesktop")), &|path| path == command);
    assert_eq!(from_app, Some(command.clone()));
    assert_eq!(resolve_command_executable(Some(&folder.join("TrailDesktop")), &|_| false), None);
}

#[test]
fn the_path_hint_names_the_link_folder() {
    let home = Path::new("/Users/dev");
    let path = ("PATH", "/usr/bin");
    let in_home = TrailCommandLink::new(home, environment(&[path]), false, None);
    assert_eq!(in_home.path_hint().as_deref(), Some(r#"export PATH="$HOME/.local/bin:$PATH""#));
    let elsewhere = TrailCommandLink::new(home, environment(&[path, (DIRECTORY, "/opt/links")]), true, None);
    assert_eq!(elsewhere.path_hint().as_deref(), Some(r#"export PATH="/opt/links:$PATH""#));
    let debug_without_override = TrailCommandLink::new(home, HashMap::new(), true, None);
    assert_eq!(debug_without_override.path_hint(), None);
}

#[test]
fn perform_reports_the_link_and_refuses_homebrew() {
    let sandbox = Sandbox::new();
    let report = sandbox.link().perform(TrailCommandLinkAction::Install).unwrap();
    assert_eq!(report.state, TrailCommandLinkStatusState::PointsHere);
    assert_eq!(report.message.as_deref(), Some("Linked."));
    assert!(report.directory_on_path);
    assert_eq!(report.path_hint, None);
    let json = serde_json::to_value(&report).unwrap();
    assert_eq!(json["state"], "points_here");
    assert_eq!(json["channel"], "app");
    assert_eq!(json["targetExists"], true);
    assert!(json.get("pathHint").is_none());

    let removed = sandbox.link().perform(TrailCommandLinkAction::Remove).unwrap();
    assert_eq!(removed.state, TrailCommandLinkStatusState::Absent);
    assert_eq!(removed.message.as_deref(), Some("Removed."));

    let cellar = sandbox.root.join("Cellar/trail/1.0.0/libexec/trail");
    make_executable(&cellar);
    let homebrew = sandbox.link_from(&cellar, false, None);
    assert_eq!(homebrew.perform(TrailCommandLinkAction::Install), Err(TrailCommandLinkError::ManagedByHomebrew));
}

// The path an agent starts.

struct Stable {
    _folder: tempfile::TempDir,
    root: PathBuf,
    physical: PathBuf,
    managed_link: PathBuf,
    home: PathBuf,
}

impl Stable {
    fn new(physical_path: &str) -> Self {
        let folder = tempfile::tempdir().unwrap();
        let root = folder.path().canonicalize().unwrap();
        let physical = root.join(physical_path);
        let home = root.join("home");
        std::fs::create_dir_all(&home).unwrap();
        make_executable(&physical);
        let managed_link = root.join("managed/trail");
        Self { _folder: folder, root, physical, managed_link, home }
    }

    fn plain() -> Self {
        Self::new("libexec/trail/trail")
    }

    fn link_at(&self, path: &Path, target: &Path) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        symlink(target, path).unwrap();
    }

    fn command_link(&self) -> TrailCommandLink {
        let directory = self.managed_link.parent().unwrap().to_string_lossy();
        TrailCommandLink::new(&self.home, environment(&[(DIRECTORY, &directory)]), true, Some(&self.physical))
    }

    fn resolve(&self, invoked: &Path) -> TrailStableExecutable {
        TrailStableExecutable::resolve(&self.command_link(), Some(invoked), Some(&self.physical))
    }

    fn ensure(&self, link: &TrailCommandLink) -> TrailStableExecutable {
        TrailStableExecutable::ensure_command_link(link, Some(&self.physical), Some(&self.physical))
    }
}

fn stable(path: &Path) -> TrailStableExecutable {
    TrailStableExecutable { path: path.to_string_lossy().into_owned(), warning: None }
}

#[test]
fn the_managed_link_wins_when_it_points_here() {
    let sandbox = Stable::plain();
    sandbox.link_at(&sandbox.managed_link, &sandbox.physical);
    let homebrew = sandbox.root.join("brew/bin/trail");
    sandbox.link_at(&homebrew, &sandbox.physical);
    assert_eq!(sandbox.resolve(&homebrew), stable(&sandbox.managed_link));
}

#[test]
fn without_a_managed_link_the_invoked_link_wins_when_it_resolves_here() {
    let sandbox = Stable::plain();
    let homebrew = sandbox.root.join("brew/bin/trail");
    sandbox.link_at(&homebrew, &sandbox.physical);
    assert_eq!(sandbox.resolve(&homebrew), stable(&homebrew));
}

#[test]
fn a_managed_link_to_another_trail_is_not_used() {
    let sandbox = Stable::plain();
    let another = sandbox.root.join("another/trail");
    make_executable(&another);
    sandbox.link_at(&sandbox.managed_link, &another);
    assert_eq!(sandbox.resolve(&sandbox.physical), stable(&sandbox.physical));
}

#[test]
fn the_physical_path_is_the_last_resort_and_warns_inside_a_homebrew_cellar() {
    let plain = Stable::plain();
    assert_eq!(plain.resolve(&plain.physical), stable(&plain.physical));

    let cellar = Stable::new("Cellar/trail/1.2.0/libexec/trail");
    let warned = cellar.resolve(&cellar.physical);
    assert_eq!(warned.path, cellar.physical.to_string_lossy());
    // The guidance names the path Homebrew keeps across upgrades, never a Trail-managed link.
    let kept = cellar.root.join("bin/trail");
    let warning = warned.warning.unwrap();
    assert!(warning.contains(&format!("Use {}", kept.display())));
    assert!(!warning.contains("cli install"));

    // Once Homebrew's link resolves here, that path is the answer and nothing warns.
    cellar.link_at(&kept, &cellar.physical);
    assert_eq!(cellar.resolve(&cellar.physical), stable(&kept));
}

#[test]
fn ensure_command_link_installs_the_missing_link_and_answers_its_path() {
    let sandbox = Stable::plain();
    assert_eq!(sandbox.command_link().state(), TrailCommandLinkState::Absent);
    assert_eq!(sandbox.ensure(&sandbox.command_link()), stable(&sandbox.managed_link));
    assert_eq!(sandbox.command_link().state(), TrailCommandLinkState::PointsHere);
}

#[test]
fn ensure_command_link_keeps_another_trails_link_and_answers_the_physical_path() {
    let sandbox = Stable::plain();
    let another = sandbox.root.join("another/trail");
    make_executable(&another);
    make_executable(&another.with_file_name("traild"));
    sandbox.link_at(&sandbox.managed_link, &another);

    assert_eq!(sandbox.ensure(&sandbox.command_link()), stable(&sandbox.physical));
    assert_eq!(std::fs::read_link(&sandbox.managed_link).unwrap(), another);
}

#[test]
fn ensure_command_link_without_a_location_falls_back_to_the_physical_path() {
    let sandbox = Stable::plain();
    let link = TrailCommandLink::new(&sandbox.home, HashMap::new(), true, Some(&sandbox.physical));
    assert_eq!(link.location(), None);
    assert_eq!(sandbox.ensure(&link), stable(&sandbox.physical));
}
