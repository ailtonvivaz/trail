use trail_android_runner::{AndroidShell, AndroidShellCommand, AndroidShellWord};

#[test]
fn quote_wraps_in_single_quotes_escapes_inner_quotes_and_keeps_the_empty_string_a_word() {
    assert_eq!(AndroidShell::quote("abc"), "'abc'");
    assert_eq!(AndroidShell::quote("it's"), "'it'\\''s'");
    assert_eq!(AndroidShell::quote(""), "''");
    assert_eq!(AndroidShell::quote("a b"), "'a b'");
}

#[test]
fn quote_unless_plain_leaves_package_names_and_pins_alone_and_quotes_anything_a_shell_reads() {
    assert_eq!(AndroidShell::quote_unless_plain("com.example.App"), "com.example.App");
    assert_eq!(AndroidShell::quote_unless_plain("2580"), "2580");
    assert_eq!(AndroidShell::quote_unless_plain(""), "''");
    for hostile in ["a&b", "a;b", "$(id)", "`id`", "a'b", "a b", "a#b", "a?b", "a*b", "a|b", "~", "a\nb", "é"] {
        assert_eq!(AndroidShell::quote_unless_plain(hostile), AndroidShell::quote(hostile), "{hostile}");
    }
}

#[test]
fn only_a_source_literal_is_trusted_and_a_runtime_string_is_a_quoted_value() {
    let url = "sample://x?a=1&b=2".to_owned();
    let command = AndroidShellCommand::new([
        "am".into(),
        "start".into(),
        "-d".into(),
        AndroidShellWord::value(url),
        AndroidShellWord::value("com.example.App"),
    ]);
    assert_eq!(command.adb_arguments(), ["shell", "am", "start", "-d", "'sample://x?a=1&b=2'", "com.example.App"]);
    assert_eq!(command.script(), "am start -d 'sample://x?a=1&b=2' com.example.App");
}

#[test]
fn every_hostile_value_comes_back_from_a_real_shell_as_one_intact_token() {
    let shell = std::path::Path::new("/bin/sh");
    if !shell.exists() {
        return;
    }
    let marker = tempfile::tempdir().unwrap();
    let pwned = marker.path().join("pwned");
    let pwned_text = pwned.to_str().unwrap();
    let values = [
        "https://example.com/a?x=1&y=2".to_owned(),
        format!("a;touch {pwned_text}"),
        format!("$(touch {pwned_text})"),
        format!("`touch {pwned_text}`"),
        "it's \"quoted\"".to_owned(),
        "sample://p#frag".to_owned(),
        "a%20b c".to_owned(),
        String::new(),
        "'".to_owned(),
        "''".to_owned(),
        "back\\slash".to_owned(),
        "*".to_owned(),
        "line\nbreak".to_owned(),
        "~/x".to_owned(),
        "a|b>c<d".to_owned(),
    ];
    for value in values {
        let word = AndroidShellWord::value(value.clone()).rendered();
        let output = std::process::Command::new(shell).arg("-c").arg(format!("printf %s {word}")).output().unwrap();
        assert_eq!(String::from_utf8_lossy(&output.stdout), value, "{value:?}");
    }
    assert!(!pwned.exists());
}
