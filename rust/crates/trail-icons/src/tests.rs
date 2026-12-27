use super::*;
use roxmltree::Document;
use std::collections::BTreeSet;
use tempfile::tempdir;

fn names(dir: &Path) -> BTreeSet<String> {
    files(dir).unwrap().iter().map(|p| p.file_name().unwrap().to_str().unwrap().to_owned()).collect()
}

#[test]
fn every_drawing_builds_for_the_clients_that_use_it() {
    let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../Design/Icons");
    let build = tempdir().unwrap();
    let root = build.path();
    generate(Format::All, &source, root).unwrap();

    let apple = root.join("Apple/Symbols.xcassets");
    let android = root.join("Android/drawable");
    let swift = fs::read_to_string(root.join("Apple/TrailIcons.swift")).unwrap();
    let sprite = fs::read_to_string(root.join("Web/trail-icons.svg")).unwrap();
    let web = Document::parse(&sprite).unwrap();
    let mut symbols = BTreeSet::from(["Contents.json".to_string()]);
    let mut drawables = BTreeSet::new();
    let mut ids = Vec::new();
    let mut registry = Vec::new();

    for d in drawings(&source).unwrap() {
        ids.push(d.name.clone());
        if d.disc {
            ids.push(format!("{}-disc", d.name));
        }
        if d.system.is_some() {
            continue;
        }
        let name = format!("trail.{}", d.name);
        let set = format!("{name}.symbolset");
        let xml = fs::read_to_string(apple.join(&set).join(format!("{name}.svg"))).unwrap();
        let template = Document::parse(&xml).unwrap();
        let masters = template.descendants().find(|n| n.attribute("id") == Some("Symbols")).unwrap();
        assert_eq!(masters.children().filter(|n| n.has_tag_name("g")).count(), 9, "{name}");
        assert!(apple.join(&set).join("Contents.json").is_file());
        symbols.insert(set);
        registry.push(format!("        \"{name}\","));

        let base = format!("trail_{}", d.name.replace('-', "_"));
        drawables.insert(format!("{base}.xml"));
        if d.disc {
            drawables.insert(format!("{base}_outline.xml"));
            drawables.insert(format!("{base}_screen.xml"));
        }
    }
    assert_eq!(names(&apple), symbols);
    assert_eq!(swift.lines().filter(|line| line.contains("\"trail.")).collect::<Vec<_>>(), registry);
    assert_eq!(names(&android), drawables);
    for file in drawables {
        let xml = fs::read_to_string(android.join(&file)).unwrap();
        let vector = Document::parse(&xml).unwrap();
        let path = vector.descendants().find(|n| n.has_tag_name("path")).unwrap();
        let data = path.attribute(("http://schemas.android.com/apk/res/android", "pathData")).unwrap();
        assert!(data.starts_with('M') && data.ends_with('Z') && data.len() < 32768, "{file}");
    }
    let actual = web
        .root_element()
        .children()
        .filter(|n| n.is_element())
        .map(|n| n.attribute("id").unwrap())
        .collect::<Vec<_>>();
    assert_eq!(actual, ids);
}

const DRAWING: &str =
    r#"<svg viewBox="0 0 20 20"><g id="regular"><path data-role="solid" d="M1 1L4 1L4 4Z"/></g></svg>"#;

#[test]
fn changing_a_drawing_to_a_system_action_removes_only_its_native_assets() {
    let source = tempdir().unwrap();
    let output = tempdir().unwrap();
    let icon = source.path().join("back.svg");
    fs::write(&icon, DRAWING).unwrap();
    let dir = output.path();
    generate(Format::All, source.path(), dir).unwrap();
    let apple = dir.join("Apple/Symbols.xcassets");
    let android = dir.join("Android/drawable");
    assert!(apple.join("trail.back.symbolset").is_dir());
    assert!(android.join("trail_back.xml").is_file());
    fs::write(android.join("trail_custom.xml"), "handmade").unwrap();
    fs::write(icon, DRAWING.replace("<svg ", r#"<svg data-system="chevron.backward" "#)).unwrap();
    generate(Format::All, source.path(), dir).unwrap();
    assert_eq!(names(&apple), BTreeSet::from(["Contents.json".to_string()]));
    assert_eq!(names(&android), BTreeSet::from(["trail_custom.xml".to_string()]));
    assert_eq!(fs::read_to_string(dir.join("Web/trail-icons.svg")).unwrap(), web_sprite(source.path()).unwrap());
    assert!(web_sprite(source.path()).unwrap().contains(r#"<symbol id="back""#));
}

fn symbol_to_retire() -> (tempfile::TempDir, std::path::PathBuf) {
    let build = tempdir().unwrap();
    output::apple(&[drawing::read("back", DRAWING).unwrap()], build.path()).unwrap();
    let set = build.path().join("Symbols.xcassets/trail.back.symbolset");
    (build, set)
}

#[test]
fn pruning_finishes_an_interrupted_removal_with_either_file_missing() {
    for missing in ["trail.back.svg", "Contents.json"] {
        let (build, set) = symbol_to_retire();
        fs::remove_file(set.join(missing)).unwrap();
        output::apple(&[], build.path()).unwrap();
        assert!(!set.try_exists().unwrap(), "leftovers after removing {missing}");
    }
}

#[test]
fn pruning_preserves_an_extra_file_and_only_removes_the_generated_files() {
    let (build, set) = symbol_to_retire();
    fs::write(set.join("extra"), "handmade").unwrap();
    output::apple(&[], build.path()).unwrap();
    assert_eq!(names(&set), BTreeSet::from(["extra".to_string()]));
    assert_eq!(fs::read_to_string(set.join("extra")).unwrap(), "handmade");
}

#[test]
fn pruning_recognizes_the_svg_and_the_metadata_for_this_name_independently() {
    for foreign in ["trail.back.svg", "Contents.json"] {
        let (build, set) = symbol_to_retire();
        let bytes = if foreign == "Contents.json" {
            fs::read_to_string(set.join(foreign)).unwrap().replace("trail.back.svg", "trail.other.svg").into_bytes()
        } else {
            vec![0xff]
        };
        fs::write(set.join(foreign), &bytes).unwrap();
        output::apple(&[], build.path()).unwrap();
        assert_eq!(names(&set), BTreeSet::from([foreign.to_string()]));
        assert_eq!(fs::read(set.join(foreign)).unwrap(), bytes);
    }
}

#[cfg(unix)]
#[test]
fn pruning_never_follows_a_symbol_set_link_or_removes_links_to_generated_files() {
    use std::os::unix::fs::symlink;
    let (build, set) = symbol_to_retire();
    let elsewhere = tempdir().unwrap();
    let external = elsewhere.path().join("symbol");
    fs::rename(&set, &external).unwrap();
    symlink(&external, &set).unwrap();
    output::apple(&[], build.path()).unwrap();
    assert_eq!(fs::read_link(&set).unwrap(), external);
    assert_eq!(names(&external), BTreeSet::from(["trail.back.svg".into(), "Contents.json".into()]));

    fs::remove_file(&set).unwrap();
    fs::create_dir(&set).unwrap();
    for name in ["trail.back.svg", "Contents.json"] {
        symlink(external.join(name), set.join(name)).unwrap();
    }
    output::apple(&[], build.path()).unwrap();
    for name in ["trail.back.svg", "Contents.json"] {
        assert_eq!(fs::read_link(set.join(name)).unwrap(), external.join(name));
    }
}

#[test]
fn invalid_file_names_and_missing_or_ambiguous_drawings_fail_before_writing() {
    let source = tempdir().unwrap();
    let output = tempdir().unwrap();
    let build = || generate(Format::All, source.path(), output.path()).unwrap_err();
    assert!(build().contains("no SVG"));
    let bad = source.path().join("bad--name.svg");
    fs::write(&bad, DRAWING).unwrap();
    assert!(build().contains("bad--name.svg"));
    fs::remove_file(bad).unwrap();
    let phone = source.path().join("phone.svg");
    fs::write(&phone, DRAWING.replace("<svg ", r#"<svg data-base="other" "#)).unwrap();
    assert!(build().contains("missing base drawing other.svg"));
    fs::write(&phone, DRAWING.replace("<svg ", r#"<svg data-disc="true" "#)).unwrap();
    fs::write(source.path().join("phone-disc.svg"), DRAWING).unwrap();
    assert!(build().contains("phone-disc.svg conflicts"));
    assert!(names(output.path()).is_empty());
}
