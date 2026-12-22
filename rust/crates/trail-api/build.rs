//! Generates the protocol types from `Contracts/openapi.yaml` and `Contracts/websocket.yaml`.
//!
//! The mapping follows what `swift-openapi-generator` does with the same schema, so both daemons put
//! the same JSON on the wire: absent optionals are omitted, `const` values are enforced on decode,
//! `additionalProperties: false` rejects unknown keys and a `oneOf` takes the first matching
//! alternative.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::path::{Path, PathBuf};

use yaml_rust2::{Yaml, YamlLoader};

const CONTRACTS: [&str; 2] = ["openapi.yaml", "websocket.yaml"];
/// Schemas the crate writes by hand; the generated module re-exports them.
const HANDWRITTEN: [(&str, &str); 1] = [("ProtocolVersion", "crate::version::ProtocolVersion")];
/// `x-trail-maximum` of the integers that need the whole unsigned 64-bit range.
const U64_MAXIMUM: &str = "18446744073709551615";

fn main() {
    let manifest = PathBuf::from(env("CARGO_MANIFEST_DIR"));
    let contracts = manifest.join("../../../Contracts");
    let mut schemas = BTreeMap::new();
    for file in CONTRACTS {
        let path = contracts.join(file);
        println!("cargo:rerun-if-changed={}", path.display());
        load(&path, &mut schemas);
    }
    println!("cargo:rerun-if-changed=build.rs");

    check_handwritten(&schemas);
    let mut generator = Generator::new(&schemas);
    for (name, schema) in &schemas {
        if !HANDWRITTEN.iter().any(|(skip, _)| skip == name) {
            generator.define_schema(name, schema);
        }
    }
    let out = PathBuf::from(env("OUT_DIR")).join("contract.rs");
    std::fs::write(&out, generator.emit()).expect("write contract.rs");
}

fn env(name: &str) -> String {
    std::env::var(name).unwrap_or_else(|_| panic!("{name} is not set"))
}

fn load(path: &Path, schemas: &mut BTreeMap<String, Yaml>) {
    let text =
        std::fs::read_to_string(path).unwrap_or_else(|error| panic!("{}: {error}", path.display()));
    let documents = YamlLoader::load_from_str(&text)
        .unwrap_or_else(|error| panic!("{}: {error}", path.display()));
    let found = documents[0]["components"]["schemas"]
        .as_hash()
        .unwrap_or_else(|| panic!("{}: no components.schemas", path.display()));
    for (name, schema) in found {
        let name = name.as_str().expect("schema name").to_owned();
        assert!(
            schemas.insert(name.clone(), schema.clone()).is_none(),
            "schema {name} is declared twice"
        );
    }
}

/// Fails the build when a hand-written type no longer covers its schema.
fn check_handwritten(schemas: &BTreeMap<String, Yaml>) {
    let properties: Vec<&str> = schemas["ProtocolVersion"]["properties"]
        .as_hash()
        .expect("ProtocolVersion.properties")
        .keys()
        .filter_map(Yaml::as_str)
        .collect();
    assert_eq!(properties, ["major", "minor"], "ProtocolVersion changed");
}

#[derive(Clone)]
enum Type {
    Text,
    Bool,
    I32,
    I64,
    U64,
    F64,
    Json,
    Named(String),
    List(Box<Type>),
    Map(Box<Type>),
}

#[derive(Clone)]
enum Const {
    Text(String),
    Integer(i64),
}

struct Field {
    json: String,
    rust: String,
    ty: Type,
    optional: bool,
    constant: Option<Const>,
    doc: Option<String>,
}

enum Definition {
    Struct { fields: Vec<Field>, strict: bool },
    Enum(Vec<(String, String)>),
    Union(Vec<(String, String)>),
    Alias(Type),
}

struct Property<'a> {
    json: String,
    schema: &'a Yaml,
    /// The schema that declares the property; inline types are named after it, so a base merged by
    /// `allOf` yields one type however many schemas extend it.
    origin: String,
}

struct Object<'a> {
    properties: Vec<Property<'a>>,
    required: BTreeSet<String>,
    strict: bool,
}

struct Generator<'a> {
    schemas: &'a BTreeMap<String, Yaml>,
    definitions: BTreeMap<String, (Option<String>, Definition)>,
    taken: BTreeSet<String>,
    inline: BTreeMap<(String, String), String>,
    /// Constant validators by function name.
    validators: BTreeMap<String, (Const, bool)>,
}

impl<'a> Generator<'a> {
    fn new(schemas: &'a BTreeMap<String, Yaml>) -> Self {
        Self {
            schemas,
            definitions: BTreeMap::new(),
            taken: schemas.keys().cloned().collect(),
            inline: BTreeMap::new(),
            validators: BTreeMap::new(),
        }
    }

    fn define_schema(&mut self, name: &str, schema: &'a Yaml) {
        let definition = self.definition(name, schema, false);
        let doc = text(&schema["description"]);
        self.definitions.insert(name.to_owned(), (doc, definition));
    }

    fn definition(&mut self, name: &str, schema: &'a Yaml, inline: bool) -> Definition {
        if let Some(target) = reference(schema) {
            return Definition::Alias(Type::Named(target));
        }
        if let Some(parts) = schema["allOf"].as_vec() {
            if let [only] = parts.as_slice()
                && let Some(target) = reference(only)
            {
                return Definition::Alias(Type::Named(target));
            }
            let object = self.object(name, schema);
            return self.structure(object);
        }
        if let Some(alternatives) = schema["oneOf"].as_vec() {
            return self.union(name, alternatives);
        }
        if let Some(values) = schema["enum"].as_vec() {
            return enumeration(name, values);
        }
        let (kind, _) = kind(schema);
        if kind == Some("object") && schema["properties"].as_hash().is_some() {
            let object = self.object(name, schema);
            return self.structure(object);
        }
        if kind == Some("object") {
            let additional = &schema["additionalProperties"];
            // A bare inline object is a free-form container, as in the Swift types.
            let free = inline && additional.is_badvalue();
            if additional.as_hash().is_some() {
                let value = self.type_of(&format!("{name}Value"), additional);
                return Definition::Alias(Type::Map(Box::new(value)));
            }
            if additional.as_bool() == Some(true) || free {
                return Definition::Alias(Type::Map(Box::new(Type::Json)));
            }
            return Definition::Struct {
                fields: Vec::new(),
                strict: additional.as_bool() == Some(false),
            };
        }
        Definition::Alias(self.type_of(&format!("{name}Item"), schema))
    }

    /// The type of a schema used in place; `name` is what an inline declaration would be called.
    fn type_of(&mut self, name: &str, schema: &'a Yaml) -> Type {
        if let Some(target) = reference(schema) {
            return Type::Named(target);
        }
        let composite = schema["oneOf"].as_vec().is_some()
            || schema["allOf"].as_vec().is_some()
            || schema["enum"].as_vec().is_some();
        let (kind, _) = kind(schema);
        if composite {
            return self.declare_inline(name, schema);
        }
        match kind {
            Some("string") => Type::Text,
            Some("boolean") => Type::Bool,
            Some("number") => Type::F64,
            Some("integer") => integer(schema),
            Some("array") => Type::List(Box::new(
                self.type_of(&format!("{name}Item"), &schema["items"]),
            )),
            Some("object") => {
                let additional = &schema["additionalProperties"];
                if schema["properties"].as_hash().is_some() || additional.as_bool() == Some(false) {
                    self.declare_inline(name, schema)
                } else if additional.as_hash().is_some() {
                    let value = self.type_of(&format!("{name}Value"), additional);
                    Type::Map(Box::new(value))
                } else {
                    Type::Map(Box::new(Type::Json))
                }
            }
            _ => match &schema["const"] {
                Yaml::String(_) => Type::Text,
                Yaml::Boolean(_) => Type::Bool,
                Yaml::Integer(_) => Type::I64,
                _ => Type::Json,
            },
        }
    }

    fn declare_inline(&mut self, wanted: &str, schema: &'a Yaml) -> Type {
        let mut name = wanted.to_owned();
        let mut suffix = 2;
        while !self.taken.insert(name.clone()) {
            name = format!("{wanted}{suffix}");
            suffix += 1;
        }
        let definition = self.definition(&name, schema, true);
        let doc = text(&schema["description"]);
        self.definitions.insert(name.clone(), (doc, definition));
        Type::Named(name)
    }

    /// Flattens an object schema, following `allOf`; a later declaration of a property replaces an
    /// earlier one.
    fn object(&self, name: &str, schema: &'a Yaml) -> Object<'a> {
        let mut object = Object {
            properties: Vec::new(),
            required: BTreeSet::new(),
            strict: false,
        };
        self.merge(name, schema, &mut object);
        object
    }

    fn merge(&self, name: &str, schema: &'a Yaml, into: &mut Object<'a>) {
        if let Some(target) = reference(schema) {
            let base = &self.schemas[&target];
            self.merge(&target, base, into);
            return;
        }
        for part in schema["allOf"].as_vec().into_iter().flatten() {
            self.merge(name, part, into);
        }
        for (key, value) in schema["properties"].as_hash().into_iter().flatten() {
            let property = Property {
                json: key.as_str().expect("property name").to_owned(),
                schema: value,
                origin: name.to_owned(),
            };
            match into.properties.iter_mut().find(|p| p.json == property.json) {
                Some(existing) => *existing = property,
                None => into.properties.push(property),
            }
        }
        for required in schema["required"].as_vec().into_iter().flatten() {
            into.required
                .insert(required.as_str().expect("required name").to_owned());
        }
        into.strict |= schema["additionalProperties"].as_bool() == Some(false);
    }

    fn structure(&mut self, object: Object<'a>) -> Definition {
        let mut used = BTreeSet::new();
        let mut fields = Vec::new();
        for property in object.properties {
            let schema = property.schema;
            let (_, nullable) = kind(schema);
            let constant = match &schema["const"] {
                Yaml::String(value) => Some(Const::Text(value.clone())),
                Yaml::Integer(value) => Some(Const::Integer(*value)),
                _ => None,
            };
            let key = (property.origin.clone(), property.json.clone());
            let ty = match self.inline.get(&key) {
                Some(existing) => Type::Named(existing.clone()),
                None => {
                    let wanted = format!("{}{}", property.origin, pascal(&property.json));
                    let ty = self.type_of(&wanted, schema);
                    if let Type::Named(declared) = &ty
                        && reference(schema).is_none()
                    {
                        self.inline.insert(key, declared.clone());
                    }
                    ty
                }
            };
            let optional = nullable || !object.required.contains(&property.json);
            if let Some(constant) = &constant {
                self.validators.insert(
                    validator_name(constant, optional),
                    (constant.clone(), optional),
                );
            }
            let base = field_name(&property.json);
            let mut rust = base.clone();
            let mut suffix = 2;
            while !used.insert(rust.clone()) {
                rust = format!("{base}_{suffix}");
                suffix += 1;
            }
            let mut doc = text(&schema["description"]);
            if let Some(constant) = &constant {
                let line = match constant {
                    Const::Text(value) => format!("Always `{value}`."),
                    Const::Integer(value) => format!("Always `{value}`."),
                };
                doc = Some(doc.map_or(line.clone(), |doc| format!("{doc}\n\n{line}")));
            }
            fields.push(Field {
                json: property.json,
                rust,
                ty,
                optional,
                constant,
                doc,
            });
        }
        Definition::Struct {
            fields,
            strict: object.strict,
        }
    }

    /// An untagged enum is exact only when every alternative rejects foreign keys. Otherwise the
    /// first permissive alternative would accept, and silently truncate, a value meant for a later
    /// one, so the union stays raw JSON and its reader picks the type from context.
    fn union(&mut self, name: &str, alternatives: &'a [Yaml]) -> Definition {
        let targets: Vec<String> = alternatives
            .iter()
            .map(|alternative| {
                reference(alternative)
                    .unwrap_or_else(|| panic!("{name}: oneOf alternative is not a $ref"))
            })
            .collect();
        if targets.iter().all(|target| self.is_strict(target)) {
            Definition::Union(
                targets
                    .into_iter()
                    .map(|target| (target.clone(), target))
                    .collect(),
            )
        } else {
            Definition::Alias(Type::Json)
        }
    }

    fn is_strict(&self, name: &str) -> bool {
        let schema = &self.schemas[name];
        match reference(schema) {
            Some(target) => self.is_strict(&target),
            None => self.object(name, schema).strict,
        }
    }

    /// Whether `from` holds `target` by value, which would make the type infinitely sized.
    fn holds(&self, from: &Type, target: &str, seen: &mut BTreeSet<String>) -> bool {
        let Type::Named(name) = from else {
            return false;
        };
        if name == target {
            return true;
        }
        if !seen.insert(name.clone()) {
            return false;
        }
        match self.definitions.get(name).map(|(_, definition)| definition) {
            Some(Definition::Struct { fields, .. }) => fields
                .iter()
                .any(|field| self.holds(&field.ty, target, seen)),
            Some(Definition::Union(variants)) => variants
                .iter()
                .any(|(_, ty)| self.holds(&Type::Named(ty.clone()), target, seen)),
            Some(Definition::Alias(ty)) => self.holds(ty, target, seen),
            _ => false,
        }
    }

    fn is_float(&self, ty: &Type) -> bool {
        match ty {
            Type::F64 => true,
            Type::List(inner) | Type::Map(inner) => self.is_float(inner),
            Type::Named(name) => matches!(
                self.definitions.get(name),
                Some((_, Definition::Alias(inner))) if self.is_float(inner)
            ),
            _ => false,
        }
    }

    fn emit(&self) -> String {
        let mut out = String::from("// Generated by build.rs from the protocol contracts.\n\n");
        for (_, path) in HANDWRITTEN {
            writeln!(out, "pub use {path};\n").unwrap();
        }
        for (name, (doc, definition)) in &self.definitions {
            write_doc(&mut out, "", doc.as_deref());
            match definition {
                Definition::Alias(ty) => {
                    writeln!(out, "pub type {name} = {};\n", render(ty)).unwrap();
                }
                Definition::Enum(variants) => write_enum(&mut out, name, variants),
                Definition::Union(variants) => {
                    out.push_str("#[derive(Debug, Clone, PartialEq, ::serde::Serialize, ::serde::Deserialize)]\n");
                    out.push_str("#[serde(untagged)]\n");
                    writeln!(out, "pub enum {name} {{").unwrap();
                    for (variant, ty) in variants {
                        let mut rendered = ty.clone();
                        if self.holds(&Type::Named(ty.clone()), name, &mut BTreeSet::new()) {
                            rendered = format!("::std::boxed::Box<{ty}>");
                        }
                        writeln!(out, "    {variant}({rendered}),").unwrap();
                    }
                    out.push_str("}\n\n");
                }
                Definition::Struct { fields, strict } => {
                    self.write_struct(&mut out, name, fields, *strict);
                }
            }
        }
        self.write_validators(&mut out);
        out
    }

    fn write_struct(&self, out: &mut String, name: &str, fields: &[Field], strict: bool) {
        out.push_str(
            "#[derive(Debug, Clone, PartialEq, ::serde::Serialize, ::serde::Deserialize)]\n",
        );
        if strict {
            out.push_str("#[serde(deny_unknown_fields)]\n");
        }
        writeln!(out, "pub struct {name} {{").unwrap();
        for field in fields {
            write_doc(out, "    ", field.doc.as_deref());
            let mut attributes = Vec::new();
            if field.rust.trim_start_matches("r#") != field.json {
                attributes.push(format!("rename = {:?}", field.json));
            }
            if field.optional {
                attributes.push("default".to_owned());
                attributes.push("skip_serializing_if = \"::std::option::Option::is_none\"".into());
            }
            if let Some(constant) = &field.constant {
                let validator = validator_name(constant, field.optional);
                attributes.push(format!("deserialize_with = \"constants::{validator}\""));
            }
            if self.is_float(&field.ty) {
                attributes.push("serialize_with = \"crate::wire::numbers\"".to_owned());
            }
            if !attributes.is_empty() {
                writeln!(out, "    #[serde({})]", attributes.join(", ")).unwrap();
            }
            let mut ty = render(&field.ty);
            if self.holds(&field.ty, name, &mut BTreeSet::new()) {
                ty = format!("::std::boxed::Box<{ty}>");
            }
            if field.optional {
                ty = format!("::std::option::Option<{ty}>");
            }
            writeln!(out, "    pub {}: {ty},", field.rust).unwrap();
        }
        out.push_str("}\n\n");
    }

    fn write_validators(&self, out: &mut String) {
        out.push_str(
            "/// Decoders that reject anything but a property's `const`.\nmod constants {\n",
        );
        for (name, (constant, optional)) in &self.validators {
            let (ty, expect, value) = match constant {
                Const::Text(value) => {
                    ("::std::string::String", "expect_text", format!("{value:?}"))
                }
                Const::Integer(value) => ("i64", "expect_integer", value.to_string()),
            };
            let (ty, body) = if *optional {
                (
                    format!("::std::option::Option<{ty}>"),
                    format!("crate::wire::{expect}(d, {value}).map(::std::option::Option::Some)"),
                )
            } else {
                (ty.to_owned(), format!("crate::wire::{expect}(d, {value})"))
            };
            writeln!(
                out,
                "    pub(super) fn {name}<'de, D: ::serde::Deserializer<'de>>(d: D) -> ::std::result::Result<{ty}, D::Error> {{\n        {body}\n    }}"
            )
            .unwrap();
        }
        out.push_str("}\n");
    }
}

fn reference(schema: &Yaml) -> Option<String> {
    let target = schema["$ref"].as_str()?;
    Some(target.rsplit('/').next().expect("$ref target").to_owned())
}

/// The schema's type and whether `null` is also allowed.
fn kind(schema: &Yaml) -> (Option<&str>, bool) {
    match &schema["type"] {
        Yaml::String(kind) => (Some(kind), false),
        Yaml::Array(kinds) => (
            kinds.iter().filter_map(Yaml::as_str).find(|k| *k != "null"),
            kinds.iter().any(|k| k.as_str() == Some("null")),
        ),
        _ => (None, false),
    }
}

fn integer(schema: &Yaml) -> Type {
    let format = schema["format"].as_str().unwrap_or_default();
    if schema["x-trail-maximum"].as_str() == Some(U64_MAXIMUM) || format.starts_with("uint") {
        Type::U64
    } else if format == "int32" {
        Type::I32
    } else {
        Type::I64
    }
}

fn enumeration(name: &str, values: &[Yaml]) -> Definition {
    let mut used = BTreeSet::new();
    let variants = values
        .iter()
        .map(|value| {
            let value = value
                .as_str()
                .unwrap_or_else(|| panic!("{name}: enum value is not a string"));
            let base = pascal(value);
            let mut variant = base.clone();
            let mut suffix = 2;
            while !used.insert(variant.clone()) {
                variant = format!("{base}{suffix}");
                suffix += 1;
            }
            (variant, value.to_owned())
        })
        .collect();
    Definition::Enum(variants)
}

fn pascal(value: &str) -> String {
    let mut name = String::new();
    for word in value.split(|c: char| !c.is_ascii_alphanumeric()) {
        let mut characters = word.chars();
        if let Some(first) = characters.next() {
            name.push(first.to_ascii_uppercase());
            name.extend(characters);
        }
    }
    if name.is_empty() {
        name.push_str("Empty");
    } else if name.starts_with(|c: char| c.is_ascii_digit()) {
        name.insert(0, 'V');
    } else if name == "Self" {
        name.push('_');
    }
    name
}

fn field_name(json: &str) -> String {
    let characters: Vec<char> = json.chars().collect();
    let mut name = String::new();
    for (index, &c) in characters.iter().enumerate() {
        if !c.is_ascii_alphanumeric() {
            name.push('_');
            continue;
        }
        if c.is_ascii_uppercase() && index > 0 {
            let previous = characters[index - 1];
            let next_is_lower = characters
                .get(index + 1)
                .is_some_and(char::is_ascii_lowercase);
            if previous.is_ascii_lowercase()
                || previous.is_ascii_digit()
                || (previous.is_ascii_uppercase() && next_is_lower)
            {
                name.push('_');
            }
        }
        name.push(c.to_ascii_lowercase());
    }
    if name.starts_with(|c: char| c.is_ascii_digit()) {
        name.insert_str(0, "n_");
    }
    match name.as_str() {
        // Keywords that cannot be raw identifiers.
        "self" | "super" | "crate" | "_" => name.push('_'),
        "as" | "async" | "await" | "break" | "const" | "continue" | "dyn" | "else" | "enum"
        | "extern" | "false" | "fn" | "for" | "gen" | "if" | "impl" | "in" | "let" | "loop"
        | "match" | "mod" | "move" | "mut" | "pub" | "ref" | "return" | "static" | "struct"
        | "trait" | "true" | "type" | "unsafe" | "use" | "where" | "while" | "abstract"
        | "become" | "box" | "do" | "final" | "macro" | "override" | "priv" | "try" | "typeof"
        | "unsized" | "virtual" | "yield" => name.insert_str(0, "r#"),
        _ => {}
    }
    name
}

fn validator_name(constant: &Const, optional: bool) -> String {
    let value = match constant {
        Const::Text(value) => format!("text_{}", field_name(&value.replace(['.', '-'], "_"))),
        Const::Integer(value) => format!("integer_{value}"),
    };
    let value = value.replace("r#", "");
    if optional {
        format!("optional_{value}")
    } else {
        value
    }
}

fn render(ty: &Type) -> String {
    match ty {
        Type::Text => "::std::string::String".into(),
        Type::Bool => "bool".into(),
        Type::I32 => "i32".into(),
        Type::I64 => "i64".into(),
        Type::U64 => "u64".into(),
        Type::F64 => "f64".into(),
        Type::Json => "::serde_json::Value".into(),
        Type::Named(name) => name.clone(),
        Type::List(inner) => format!("::std::vec::Vec<{}>", render(inner)),
        Type::Map(inner) => format!(
            "::std::collections::BTreeMap<::std::string::String, {}>",
            render(inner)
        ),
    }
}

fn text(value: &Yaml) -> Option<String> {
    value.as_str().map(|text| text.trim().to_owned())
}

fn write_doc(out: &mut String, indent: &str, doc: Option<&str>) {
    if let Some(doc) = doc {
        for line in doc.lines() {
            writeln!(out, "{indent}#[doc = {:?}]", format!(" {line}")).unwrap();
        }
    }
}

fn write_enum(out: &mut String, name: &str, variants: &[(String, String)]) {
    out.push_str("#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, ::serde::Serialize, ::serde::Deserialize)]\n");
    writeln!(out, "pub enum {name} {{").unwrap();
    for (variant, value) in variants {
        writeln!(out, "    #[serde(rename = {value:?})]\n    {variant},").unwrap();
    }
    out.push_str("}\n\n");
    writeln!(out, "impl {name} {{").unwrap();
    out.push_str("    /// The wire value.\n    pub fn as_str(&self) -> &'static str {\n        match self {\n");
    for (variant, value) in variants {
        writeln!(out, "            Self::{variant} => {value:?},").unwrap();
    }
    out.push_str("        }\n    }\n}\n\n");
}
