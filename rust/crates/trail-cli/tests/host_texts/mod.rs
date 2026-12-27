/// The golden texts are the Mac's. Another host has its own name in them, so its lines break elsewhere.
pub fn comparable(help: &str) -> String {
    if cfg!(target_os = "macos") {
        return help.to_owned();
    }
    let words = help.split_whitespace().collect::<Vec<_>>().join(" ");
    words.replace(trail_base::THIS_HOST, "this Mac").replace(trail_base::THE_HOST, "the Mac")
}
