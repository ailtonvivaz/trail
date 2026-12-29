//! Builds the web mirror's icon sprite and the daemon's REST operation table, and gives `traild.exe` its
//! file details on Windows.
//! Each entry records the method, path, operation ID and request inputs declared in
//! `Contracts/openapi.yaml` so the daemon routes and reads exactly what the contract declares.

use std::fmt::Write as _;
use std::path::PathBuf;

use yaml_rust2::{Yaml, YamlLoader};

const METHODS: [&str; 7] = ["get", "put", "post", "delete", "options", "head", "patch"];

/// The component a `$ref` names, or the value itself.
fn resolve<'a>(document: &'a Yaml, value: &'a Yaml) -> &'a Yaml {
    match value["$ref"].as_str() {
        Some(reference) => {
            let path = reference.strip_prefix("#/").unwrap_or_else(|| panic!("unsupported $ref {reference}"));
            let mut target = document;
            for part in path.split('/') {
                target = &target[part];
            }
            assert!(!target.is_badvalue(), "unresolved $ref {reference}");
            target
        }
        None => value,
    }
}

fn main() {
    trail_version_info::link(&trail_version_info::Program {
        target: "traild",
        description: "Trail daemon",
        original_filename: "traild.exe",
    });
    let manifest = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR is set"));
    let contract = manifest.join("../../../Contracts/openapi.yaml");
    println!("cargo:rerun-if-changed={}", contract.display());
    println!("cargo:rerun-if-changed=build.rs");
    let text = std::fs::read_to_string(&contract).unwrap_or_else(|error| panic!("{}: {error}", contract.display()));
    let documents = YamlLoader::load_from_str(&text).unwrap_or_else(|error| panic!("{}: {error}", contract.display()));
    let document = &documents[0];
    let paths = document["paths"].as_hash().expect("openapi.yaml has paths");
    let mut out = String::from("&[\n");
    for (path, item) in paths {
        let path = path.as_str().expect("a path is text");
        for method in METHODS {
            let operation = &item[method];
            if operation.is_badvalue() {
                continue;
            }
            let id = operation["operationId"].as_str().unwrap_or_else(|| panic!("{method} {path} has no operationId"));
            let mut query = Vec::new();
            let mut confirms = false;
            let shared = item["parameters"].as_vec().cloned().unwrap_or_default();
            let own = operation["parameters"].as_vec().cloned().unwrap_or_default();
            for parameter in shared.iter().chain(own.iter()) {
                let parameter = resolve(document, parameter);
                let name = parameter["name"].as_str().unwrap_or_else(|| panic!("{id}: a parameter has no name"));
                match parameter["in"].as_str() {
                    Some("query") => {
                        let required = parameter["required"].as_bool().unwrap_or(false);
                        query.push(format!("ContractQueryItem {{ name: {name:?}, required: {required} }}"));
                    }
                    Some("header") if name == "Trail-Confirm" => confirms = true,
                    Some("header" | "path") => {}
                    other => panic!("{id}: parameter {name} is in {other:?}"),
                }
            }
            let request_body = match &operation["requestBody"] {
                body if body.is_badvalue() => "None".to_owned(),
                body => {
                    let body = resolve(document, body);
                    let required = body["required"].as_bool().unwrap_or(false);
                    let content =
                        body["content"].as_hash().unwrap_or_else(|| panic!("{id}: a request body has no content"));
                    let types: Vec<String> =
                        content.keys().map(|key| format!("{:?}", key.as_str().expect("a type is text"))).collect();
                    format!(
                        "Some(ContractRequestBody {{ required: {required}, content_types: &[{}] }})",
                        types.join(", ")
                    )
                }
            };
            writeln!(
                out,
                "    ContractOperation {{ method: {:?}, path: {:?}, operation_id: {:?}, query: &[{}], confirms: {confirms}, request_body: {request_body} }},",
                method.to_ascii_uppercase(),
                path,
                id,
                query.join(", "),
            )
            .expect("writing to a String");
        }
    }
    out.push(']');
    let out_dir = PathBuf::from(std::env::var_os("OUT_DIR").expect("OUT_DIR is set"));
    std::fs::write(out_dir.join("contract_operations.rs"), out).expect("write contract_operations.rs");

    let icons = manifest.join("../../../Design/Icons");
    println!("cargo:rerun-if-changed={}", icons.display());
    trail_icons::generate(trail_icons::Format::Web, &icons, &out_dir).expect("generate web mirror icons");
}
