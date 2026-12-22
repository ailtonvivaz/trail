use std::collections::BTreeMap;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_session::SecretMask;

use super::Scenario;

/// The values of a Scenario's variables for one Run.
///
/// The client gathers what the user gave (`--env`, an env file, its own process environment) for
/// the declared names only; the daemon applies defaults here, the same for every surface.
#[derive(Debug, Clone)]
pub struct ScenarioEnvironment {
    pub values: BTreeMap<String, String>,
    /// Hides the secret values in the text Trail writes about the Run.
    pub mask: SecretMask,
}

impl ScenarioEnvironment {
    pub fn new(scenario: &Scenario, provided: &BTreeMap<String, String>) -> TrailResult<Self> {
        let undeclared: Vec<&str> =
            provided.keys().map(String::as_str).filter(|key| scenario.variable(key).is_none()).collect();
        if !undeclared.is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                format!("Not declared in the scenario's vars: {}.", undeclared.join(", ")),
            ));
        }
        let mut values = BTreeMap::new();
        let mut missing = Vec::new();
        for variable in &scenario.vars {
            match provided.get(&variable.name).or(variable.default_value.as_ref()) {
                Some(value) => {
                    values.insert(variable.name.clone(), value.clone());
                }
                None => missing.push(variable.name.as_str()),
            }
        }
        if !missing.is_empty() {
            let mut error = TrailError::new(
                TrailErrorCode::InvalidArgument,
                format!("No value for {}; pass --env NAME=value.", missing.join(", ")),
            );
            for name in missing {
                error = error.detail("variable", name);
            }
            return Err(error);
        }
        let secrets = scenario.vars.iter().filter(|variable| variable.secret);
        let mask = SecretMask::new(secrets.filter_map(|variable| values.get(&variable.name).cloned()));
        Ok(Self { values, mask })
    }
}
