use std::{env, path::Path, process::ExitCode};
use trail_icons::{Format, generate};

fn run() -> Result<(), String> {
    const USAGE: &str = "usage: trail-icons <apple|android|web|all> <SVG folder> <output folder>";
    let args: Vec<_> = env::args_os().skip(1).collect();
    let [format, source, output] = args.as_slice() else { return Err(USAGE.into()) };
    let format = match format.to_str() {
        Some("apple") => Format::Apple,
        Some("android") => Format::Android,
        Some("web") => Format::Web,
        Some("all") => Format::All,
        _ => return Err(USAGE.into()),
    };
    generate(format, Path::new(source), Path::new(output))
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("trail-icons: {error}");
            ExitCode::FAILURE
        }
    }
}
