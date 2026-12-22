//! Writes the table of the contract's REST operations from `Contracts/openapi.yaml`: every method,
//! path and `operationId`, so the daemon routes exactly what the contract declares.

use std::fmt::Write as _;
use std::path::PathBuf;

use yaml_rust2::YamlLoader;

const METHODS: [&str; 7] = ["get", "put", "post", "delete", "options", "head", "patch"];

fn main() {
    let manifest = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR is set"));
    let contract = manifest.join("../../../Contracts/openapi.yaml");
    println!("cargo:rerun-if-changed={}", contract.display());
    println!("cargo:rerun-if-changed=build.rs");
    let text = std::fs::read_to_string(&contract).unwrap_or_else(|error| panic!("{}: {error}", contract.display()));
    let documents = YamlLoader::load_from_str(&text).unwrap_or_else(|error| panic!("{}: {error}", contract.display()));
    let paths = documents[0]["paths"].as_hash().expect("openapi.yaml has paths");
    let mut out = String::from("&[\n");
    for (path, item) in paths {
        let path = path.as_str().expect("a path is text");
        for method in METHODS {
            let operation = &item[method];
            if operation.is_badvalue() {
                continue;
            }
            let id = operation["operationId"].as_str().unwrap_or_else(|| panic!("{method} {path} has no operationId"));
            writeln!(
                out,
                "    ContractOperation {{ method: {:?}, path: {:?}, operation_id: {:?} }},",
                method.to_ascii_uppercase(),
                path,
                id
            )
            .expect("writing to a String");
        }
    }
    out.push(']');
    let target = PathBuf::from(std::env::var("OUT_DIR").expect("OUT_DIR is set")).join("contract_operations.rs");
    std::fs::write(&target, out).expect("write contract_operations.rs");
}
