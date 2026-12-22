//! What a caller observes: the parsed values, or the text and exit code of a refusal.

use trail_args::{Arg, Command, Context, Exit, Parent, Parsing, ValidationError, arguments, parse};

arguments! {
    pub struct Tap {
        at: Option<String> = Arg::option().help("Where."),
        count: u32 = Arg::option().short('c', true).default_value("1"),
        json: bool = Arg::flag(),
        boot: bool = Arg::flag().inversion().default_value("true"),
        keep: Option<bool> = Arg::flag().inversion(),
        names: Vec<String> = Arg::argument(),
        rest: Vec<String> = Arg::option().long("rest").parsing(Parsing::UpToNextOption),
    }
    validate = positive;
}

fn positive(tap: &Tap) -> Result<(), ValidationError> {
    if tap.count == 0 {
        return Err(ValidationError("count must be positive".into()));
    }
    Ok(())
}

fn command() -> Command<Tap> {
    let tap = Command::new("tap").runs(<Tap as trail_args::Arguments>::declarations(), |matches| {
        <Tap as trail_args::Arguments>::from_matches(matches)
    });
    Command::new("tool").subcommand(tap)
}

fn run(line: &str) -> Result<Tap, Exit> {
    let arguments: Vec<String> = line.split_whitespace().map(str::to_owned).collect();
    parse(&command(), &arguments, &Context { columns: 80, shell: None })
}

fn refusal(line: &str) -> String {
    match run(line) {
        Ok(_) => panic!("{line:?} parsed"),
        Err(exit) => {
            assert_eq!(exit.code, 64, "{line:?}");
            exit.stderr
        }
    }
}

#[test]
fn values_defaults_and_joined_names() {
    let tap = run("tap --at=1,2 -c3 --json --no-boot Ada --rest a b --keep").expect("parses");
    assert_eq!(tap.at.as_deref(), Some("1,2"));
    assert_eq!((tap.count, tap.json, tap.boot, tap.keep), (3, true, false, Some(true)));
    assert_eq!(tap.names, ["Ada"]);
    assert_eq!(tap.rest, ["a", "b"]);

    let tap = run("tap").expect("parses");
    assert_eq!((tap.count, tap.json, tap.boot, tap.keep), (1, false, true, None));
}

#[test]
fn everything_after_the_terminator_is_positional() {
    let tap = run("tap -- --json -c").expect("parses");
    assert_eq!(tap.names, ["--json", "-c"]);
    assert!(!tap.json);
}

#[test]
fn refusals_say_what_was_wrong() {
    assert!(refusal("tap --jsn").starts_with("Error: Unknown option '--jsn'. Did you mean '--json'?\n"));
    assert!(refusal("tap --count x").starts_with("Error: The value 'x' is invalid for '--count <count>'"));
    assert!(refusal("tap --at").starts_with("Error: Missing value for '--at <at>'\n"));
    assert!(refusal("tap -c 0").starts_with("Error: count must be positive\n"));
    assert!(refusal("tap -c 0").ends_with("  See 'tool tap --help' for more information.\n"));
}

arguments! {
    pub struct Logs {
        device: Option<String> = Arg::option(),
        json: bool = Arg::flag(),
    }
}

arguments! {
    pub struct Export {
        logs: Parent<Logs>,
        archive: String = Arg::option(),
    }
}

#[derive(Debug, PartialEq)]
enum Parsed {
    Logs(Logs),
    Export(Export),
}

fn logs() -> Command<Parsed> {
    let export = Command::new("export").runs(<Export as trail_args::Arguments>::declarations(), |matches| {
        <Export as trail_args::Arguments>::from_matches(matches).map(Parsed::Export)
    });
    let logs =
        Command::new("logs").subcommand(export).runs(<Logs as trail_args::Arguments>::declarations(), |matches| {
            <Logs as trail_args::Arguments>::from_matches(matches).map(Parsed::Logs)
        });
    Command::new("tool").subcommand(logs)
}

#[test]
fn a_subcommand_reads_what_the_command_above_received_on_either_side_of_its_name() {
    let expected = Parsed::Export(Export {
        logs: Parent(Logs { device: Some("TESTSERIAL01".to_owned()), json: true }),
        archive: "out".to_owned(),
    });
    for line in [
        "logs --device TESTSERIAL01 --json export --archive out",
        "logs export --device TESTSERIAL01 --archive out --json",
    ] {
        let arguments: Vec<String> = line.split_whitespace().map(str::to_owned).collect();
        let parsed = parse(&logs(), &arguments, &Context { columns: 80, shell: None }).expect(line);
        assert_eq!(parsed, expected, "{line:?}");
    }
}
