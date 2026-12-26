//! `trail-conformance <reference home> <candidate home> [filter]`: asks two running daemons the same
//! things and prints how they differ. Exits 1 when they do.

use std::path::Path;
use std::process::ExitCode;
use trail_conformance::endpoint::Endpoint;
use trail_conformance::{Outcome, rest, websocket};

#[tokio::main(flavor = "current_thread")]
async fn main() -> ExitCode {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let [reference, candidate, rest @ ..] = arguments.as_slice() else {
        eprintln!("usage: trail-conformance <reference home> <candidate home> [filter]");
        return ExitCode::from(2);
    };
    match run(Path::new(reference), Path::new(candidate), rest.first().map_or("", String::as_str)).await {
        Ok(outcomes) => report(&outcomes),
        Err(error) => {
            eprintln!("trail-conformance: {error}");
            ExitCode::from(2)
        }
    }
}

async fn run(reference: &Path, candidate: &Path, filter: &str) -> Result<Vec<Outcome>, String> {
    let (reference, candidate) = (Endpoint::in_home(reference)?, Endpoint::in_home(candidate)?);
    let mut outcomes = rest::compare(&reference, &candidate, filter).await?;
    outcomes.extend(websocket::compare(&reference, &candidate, filter).await);
    Ok(outcomes)
}

const SHOWN_PER_CASE: usize = 8;

fn report(outcomes: &[Outcome]) -> ExitCode {
    let different: Vec<&Outcome> = outcomes.iter().filter(|outcome| !outcome.differences.is_empty()).collect();
    for outcome in &different {
        println!("{}", outcome.case);
        for difference in outcome.differences.iter().take(SHOWN_PER_CASE) {
            println!("  {difference}");
        }
        if let Some(more) = outcome.differences.len().checked_sub(SHOWN_PER_CASE).filter(|more| *more > 0) {
            println!("  and {more} more");
        }
    }
    for slow in outcomes.iter().filter(|outcome| outcome.took.as_secs() >= 2) {
        println!("slow: {} took {:.1} s", slow.case, slow.took.as_secs_f64());
    }
    println!("{} of {} cases answered the same", outcomes.len() - different.len(), outcomes.len());
    if different.is_empty() { ExitCode::SUCCESS } else { ExitCode::FAILURE }
}
