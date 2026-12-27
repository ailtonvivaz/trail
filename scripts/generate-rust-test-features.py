#!/usr/bin/env python3
"""Generate rust/crates/trail-test-features/Cargo.toml: the features the whole workspace gives each shared library.

  generate-rust-test-features.py          write the file
  generate-rust-test-features.py --check  write nothing; exit 1 if testing one crate still builds a library apart

Cargo gives a library only the features the chosen packages ask for, so `cargo test -p a` and `cargo test -p b`
would each build their own tokio and everything above it. Every crate has trail-test-features as a development
dependency: their tests then share one build. `cargo build` leaves it out, so `trail` and `traild` do not change.
Run it after adding a dependency or a feature.
"""
import argparse
import collections
import json
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

RUST = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "rust")
NAME = "trail-test-features"
FOLDER = os.path.join(RUST, "crates", NAME)
TARGETS = {"macos": "aarch64-apple-darwin", "linux": "x86_64-unknown-linux-gnu", "windows": "x86_64-pc-windows-msvc"}
# Trail's own test fakes that almost every crate uses. The others would make a base crate's tests build the
# crates above it.
OWN = ("trail-base", "trail-device")

HEAD = f"""# Written by scripts/generate-rust-test-features.py, which says what it is for. Do not edit.
[package]
name = "{NAME}"
description = "The library features every Trail test build shares. No code, and never part of a binary."
version.workspace = true
edition.workspace = true
license.workspace = true
publish.workspace = true

[lib]
# No examples in its documentation: nothing to run.
doctest = false

[lints]
workspace = true
"""

BUILD = '''//! Cargo reads build dependencies only of a package with a build script.

fn main() {
    // Without it cargo watches the whole folder, and a new checkout compiles every crate again.
    println!("cargo:rerun-if-changed=build.rs");
}
'''


def cargo(*arguments):
    result = subprocess.run(["cargo", *arguments], cwd=RUST, capture_output=True, encoding="utf-8")
    if result.returncode:
        sys.exit(result.stderr)
    return result.stdout


def metadata(*arguments):
    return json.loads(cargo("metadata", "--format-version", "1", *arguments))


def builds(target, member):
    """The feature sets each package is built with when `member` is tested."""
    found = collections.defaultdict(set)
    text = cargo("tree", "--target", target, "-e", "normal,build,dev", "--prefix", "none", "--no-dedupe",
                 "-f", "{p}|{f}", "-p", member)
    for line in text.splitlines():
        if "|" in line:
            package, features = line.replace(" (*)", "").split("|", 1)
            name, version = package.split(" ")[:2]
            found[name, version.removeprefix("v")].add(features)
    return found


def varying(target, members):
    """The packages whose features depend on the crate tested. Two sets inside one test build are the host's and
    the target's: that alone is not a variation."""
    with ThreadPoolExecutor(6) as pool:
        every = list(pool.map(lambda member: builds(target, member), members))
    sets = collections.defaultdict(set)
    for found in every:
        for package, features in found.items():
            sets[package] |= features
    return {package for package, features in sets.items() if len(features) > 1}, sets


def write(text):
    os.makedirs(os.path.join(FOLDER, "src"), exist_ok=True)
    with open(os.path.join(FOLDER, "Cargo.toml"), "w", encoding="utf-8", newline="") as file:
        file.write(text)
    with open(os.path.join(FOLDER, "src", "lib.rs"), "w", encoding="utf-8", newline="") as file:
        file.write("//! Nothing here: the features are in Cargo.toml.\n")
    with open(os.path.join(FOLDER, "build.rs"), "w", encoding="utf-8", newline="") as file:
        file.write(BUILD)


def graph(target):
    """Every library's features in the whole workspace, and which ones build scripts and macros use."""
    data = metadata("--filter-platform", target)
    packages = {package["id"]: package for package in data["packages"]}
    nodes = {node["id"]: node for node in data["resolve"]["nodes"]}
    is_macro = lambda id: any("proc-macro" in item["kind"] for item in packages[id]["targets"])
    host, waiting = set(), []
    for id, node in nodes.items():
        for edge in node["deps"]:
            kinds = {kind["kind"] for kind in edge["dep_kinds"]}
            if "build" in kinds or is_macro(edge["pkg"]):
                waiting.append(edge["pkg"])
    while waiting:
        id = waiting.pop()
        if id not in host:
            host.add(id)
            waiting += [e["pkg"] for e in nodes[id]["deps"] if any(k["kind"] is None for k in e["dep_kinds"])]
    used, waiting = set(), list(data["workspace_members"])
    while waiting:
        id = waiting.pop()
        if id not in used and not is_macro(id):
            used.add(id)
            waiting += [e["pkg"] for e in nodes[id]["deps"] if any(k["kind"] in (None, "dev") for k in e["dep_kinds"])]
    key = lambda id: (packages[id]["name"], packages[id]["version"])
    return ({key(id): sorted(f for f in node["features"] if not f.startswith("_")) for id, node in nodes.items()},
            {key(id) for id in used}, {key(id) for id in host})


def entry(package, features):
    name, version = package
    major = version.split(".")
    short = major[0] if major[0] != "0" else ".".join(major[:2])
    alias = f"{name}-{short.replace('.', '-')}"
    return (f'{alias} = {{ package = "{name}", version = "{short}", default-features = false, '
            f"features = {json.dumps(features)} }}")


def manifest(chosen, own):
    tables = {}
    for system, target in TARGETS.items():
        features, used, host = graph(target)
        packages = sorted(package for package in chosen[target] if package[0] not in own)
        tables[system] = tuple(
            {entry(package, features[package]) for package in packages if package in side} for side in (used, host))
    text = HEAD
    for index, kind in enumerate(("dependencies", "build-dependencies")):
        for system, sides in tables.items():
            lines = sorted(sides[index])
            if lines:
                text += f"\n[target.'cfg(target_os = \"{system}\")'.{kind}]\n" + "\n".join(lines) + "\n"
    return text + "\n[dependencies]\n" + "".join(
        f'{name} = {{ workspace = true, features = ["testing"] }}\n' for name in OWN)


def depend(members):
    """Gives every crate the development dependency."""
    for member in metadata("--no-deps")["packages"]:
        if member["name"] not in members or any(dep["name"] == NAME for dep in member["dependencies"]):
            continue
        with open(member["manifest_path"], encoding="utf-8", newline="") as file:
            text = file.read()
        line = f"{NAME}.workspace = true\n"
        if "\n[dev-dependencies]\n" in text:
            text = text.replace("\n[dev-dependencies]\n", "\n[dev-dependencies]\n" + line, 1)
        elif "\n[lints]\n" in text:
            text = text.replace("\n[lints]\n", f"\n[dev-dependencies]\n{line}\n[lints]\n", 1)
        else:
            text = text.rstrip("\n") + f"\n\n[dev-dependencies]\n{line}"
        with open(member["manifest_path"], "w", encoding="utf-8", newline="") as file:
            file.write(text)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true")
    check = parser.parse_args().check
    if not check:
        write(HEAD)
    members = sorted(package["name"] for package in metadata("--no-deps")["packages"] if package["name"] != NAME)
    own = {name for name in members}
    if check:
        failed = False
        for target in TARGETS.values():
            _, used, host = graph(target)
            packages, sets = varying(target, members)
            for package in sorted(packages):
                allowed = 2 if package in used and package in host else 1
                if package[0] not in own and len(sets[package]) > allowed:
                    failed = True
                    print(f"{target}: {package[0]} {package[1]} has {len(sets[package])} builds")
        if failed:
            sys.exit("Run scripts/generate-rust-test-features.py")
        return
    chosen = {target: varying(target, members)[0] for target in TARGETS.values()}
    write(manifest(chosen, own))
    depend(members)
    # The shared features bring in packages of their own.
    for target in TARGETS.values():
        chosen[target] |= varying(target, members)[0]
    write(manifest(chosen, own))


if __name__ == "__main__":
    main()
