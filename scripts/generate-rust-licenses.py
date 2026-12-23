#!/usr/bin/env python3
"""Generate rust/THIRD_PARTY_LICENSES.txt: every third-party crate linked into the Rust `trail` and `traild`,
its license, its copyright holders and the license texts the packages carry.

  generate-rust-licenses.py              write the file
  generate-rust-licenses.py --check      write nothing; exit 1 if the file is stale
  generate-rust-licenses.py --check-lock the same from Cargo.lock alone: no cargo, no network

The crates are the normal dependency graph of both binaries on every platform of TARGETS, as `cargo tree`
resolves it from Cargo.lock; the texts are read from the packages cargo downloaded. Of a choice of licenses
(OR) the most permissive is used. A crate that offers only a license outside PREFERENCE fails the run: Trail
takes no copyleft dependency.

--check-lock compares a digest of Cargo.lock's external packages, written in the file: it notices a crate
added, removed or upgraded. Only --check notices a feature or a platform change with the same packages.
"""
import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import textwrap

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RUST = os.path.join(ROOT, "rust")
LOCK = os.path.join(RUST, "Cargo.lock")
OUTPUT = os.path.join(RUST, "THIRD_PARTY_LICENSES.txt")
BINARIES = ("trail-daemon", "trail-cli")
TARGETS = {"Linux": "x86_64-unknown-linux-gnu", "macOS": "aarch64-apple-darwin", "Windows": "x86_64-pc-windows-msvc"}

BANNER = "=" * 100
RULE = "-" * 100
DIGEST = "Cargo.lock packages: sha256 "

# Every license Trail accepts, the one it takes first when a crate offers a choice.
PREFERENCE = ("MIT", "ISC", "BSD-2-Clause", "BSD-3-Clause", "Zlib", "0BSD", "MIT-0", "BSL-1.0", "Unlicense", "CC0-1.0",
              "Apache-2.0", "Apache-2.0 WITH LLVM-exception", "Unicode-3.0")
# How each license reads in a file, and the word a file name uses for it.
MARKERS = {
    "MIT": r"free of charge, to any person obtaining a copy of this software and associated",
    "ISC": r"Permission to use, copy, modify, and(/or)? distribute this software",
    "BSD-2-Clause": r"Redistributions? of source code must retain(?!.*(Neither the name|names? of .{0,80}contributors may))",
    "BSD-3-Clause": r"Redistributions? of source code must retain.*(Neither the name|names? of .{0,80}contributors may)",
    "Zlib": r"This software is provided 'as-is'",
    "BSL-1.0": r"Boost Software License",
    "Unlicense": r"free and unencumbered software",
    "CC0-1.0": r"CC0 1\.0 Universal",
    "Apache-2.0": r"Apache License,? Version 2\.0, January 2004",
    "Unicode-3.0": r"UNICODE LICENSE V3",
}
NAMED = {"apache": "Apache-2.0", "mit": "MIT", "zlib": "Zlib", "bsd": "BSD-3-Clause", "boost": "BSL-1.0", "bsl": "BSL-1.0",
         "unlicense": "Unlicense", "cc0": "CC0-1.0", "0bsd": "0BSD",
         # Never used, only offered beside a license that is.
         **dict.fromkeys(("gpl", "gplv2", "gplv3", "lgpl", "agpl"), "GPL")}
LICENSE_FILE = re.compile(r"(licen[sc]e|copying|copyright|notice|unlicense)", re.I)
NOT_TEXT = (".rs", ".c", ".h", ".yml", ".yaml", ".toml", ".json", ".py", ".sh")
# Folders of a package that are not compiled into Trail. SQLCipher is an alternative to the SQLite Trail builds.
SKIPPED = {".github", "test", "tests", "benches", "examples", "testdata", "sqlcipher"}
TITLE = re.compile(r"^[\s#=*-]*(the )?(MIT|ISC|BSD|zlib|modified|new|simplified|[23][- ]clause)[\w\s().,:/\"'-]*licen[sc]e"
                   r"[\s()\w.:*-]*$|^[\s#=*-]+$", re.I)
BODY_START = re.compile(r"(Permission |Redistribution |This software is provided|This is free and unencumbered)", re.I)
HOLDER = re.compile(r"[\s/]*Copyright (\(c\)|\(C\)|©|\d{4}|[A-Z][a-z]+[ .](?!Grant|Subject))")
END_OF_APACHE = "END OF TERMS AND CONDITIONS"

# What Trail uses that is no crate.
OTHER = """* libva interface - MIT - Copyright (c) 2007-2011 Intel Corporation. All Rights Reserved. -
  https://github.com/intel/libva (trail-h264 declares part of its C interface, written from its headers;
  the library is the system's, loaded at run time on Linux and not bundled)"""


class LicenseError(Exception):
    pass


def choose(expression):
    """The licenses used for an SPDX expression ("/" is the old way to write OR), best alternative first."""
    tokens = re.findall(r"\(|\)|[\w.+-]+", expression.replace("/", " OR "))
    position = 0

    def peek():
        return tokens[position] if position < len(tokens) else None

    def take():
        nonlocal position
        position += 1
        return tokens[position - 1]

    def term():
        if peek() is None:
            raise LicenseError("no license in %r" % expression)
        name = take()
        if name == "(":
            inner = either()
            if peek() != ")":
                raise LicenseError("unbalanced %r" % expression)
            take()
            return inner
        if peek() == "WITH":
            take()
            name += " WITH " + take()
        return (name,)

    def both():
        found = term()
        while peek() == "AND":
            take()
            other = term()
            found = None if found is None or other is None else tuple(dict.fromkeys(found + other))
        return found

    def rank(option):
        return max(PREFERENCE.index(name) for name in option), len(option)

    def either():
        options = [both()]
        while peek() == "OR":
            take()
            options.append(both())
        accepted = [o for o in options if o is not None and all(name in PREFERENCE for name in o)]
        return min(accepted, key=rank) if accepted else None

    chosen = either()
    if peek() is not None:
        raise LicenseError("cannot read %r" % expression)
    if chosen is None:
        raise LicenseError("%r is not a license Trail accepts" % expression)
    return chosen


def squeeze(text):
    return re.sub(r"\s+", " ", text).strip()


def licenses_in(text):
    flat = squeeze(text)
    return {name for name, marker in MARKERS.items() if re.search(marker, flat, re.I)}


def holders_in(text):
    return [re.sub(r"\s*(\(see| or)$", "", squeeze(line)).lstrip("/ ") for line in text.split("\n") if HOLDER.match(line)]


def split(text):
    """(holders, body) of a file that is one plain license; ([], text) where taking the holders out could lose
    something, which keeps the file whole."""
    found = licenses_in(text)
    if found == {"Apache-2.0"} and END_OF_APACHE in text and text.lstrip().startswith("Apache License"):
        body, _, appendix = text.partition(END_OF_APACHE)
        extra = [line.strip() for line in appendix.split("\n") if re.match(r"\s*Copyright .*\d{4}", line)]
        if "Exceptions" not in appendix:
            return extra, body + END_OF_APACHE
    if len(found) != 1 or found & {"Apache-2.0", "Unicode-3.0", "CC0-1.0"}:
        return [], text
    lines = text.split("\n")
    start = next((i for i, line in enumerate(lines) if BODY_START.match(line.strip())), None)
    if start is None or start > 12:
        return [], text
    holders = [squeeze(line) for line in lines[:start] if line.strip() and not TITLE.match(line)]
    if any(not re.search(r"copyright|\(c\)|©|all rights reserved", holder, re.I) for holder in holders):
        return [], text
    return holders, "\n".join(lines[start:])


def package_texts(folder, chosen, named=None):
    """The license files of a package: those that apply, [(relative path, text)], and the texts of the others."""
    paths = []
    for base, folders, files in os.walk(folder):
        folders[:] = sorted(f for f in folders if f not in SKIPPED)
        paths += [os.path.relpath(os.path.join(base, f), folder) for f in sorted(files)
                  if LICENSE_FILE.search(f) and not f.endswith(NOT_TEXT)]
    if named and os.path.isfile(os.path.join(folder, named)) and os.path.normpath(named) not in paths:
        paths.append(os.path.normpath(named))

    def declined(path):
        # LICENSE-APACHE of a crate used under MIT: the choice not taken.
        words = re.split(r"[^a-z0-9]+", os.path.basename(path).lower())
        ids = {NAMED[word] for word in words if word in NAMED}
        family = {name.split("-")[0] for name in chosen}
        return os.path.dirname(path) == "" and ids and not {name.split("-")[0] for name in ids} & family

    texts, others = [], []
    for path in paths:
        with open(os.path.join(folder, path), encoding="utf-8", errors="replace") as file:
            text = file.read().replace("\r\n", "\n").replace("\f", "").strip("\n")
        text = "\n".join(line.rstrip() for line in text.split("\n"))
        if declined(path):
            others.append(text)
        elif text.strip():
            texts.append((path, text))
    return texts, others


def describe(crates):
    """The whole document from [{name, version, license, authors, repository, platforms, texts, declined}]."""
    groups = {}  # squeezed body -> {"text", "whole", "users", "licenses"}
    entries = []
    for crate in crates:
        try:
            chosen = choose(crate["license"] or "")
        except LicenseError as error:
            raise LicenseError("%s %s: %s" % (crate["name"], crate["version"], error)) from None
        label = "%s %s" % (crate["name"], crate["version"])
        holders, covered = [], set()
        for _, text in crate["texts"]:
            found, body = split(text)
            holders += found
            covered |= licenses_in(text)
            group = groups.setdefault(squeeze(body).lower(), {"text": body, "users": [], "licenses": licenses_in(text)})
            if label not in group["users"]:
                group["users"].append(label)
            holders += holders_in(body)
        # The file of the license not taken can be the one that names the holder.
        holders = holders or [holder for text in crate["declined"] for holder in holders_in(text)]
        own_text = any(os.path.dirname(path) == "" for path, _ in crate["texts"])
        if not holders or not own_text:
            authors = [re.sub(r"\s*<[^>]*>", "", author) for author in crate["authors"]]
            holders.append("%s (crate authors%s)" % (
                ", ".join(authors) or "the authors of " + (crate["repository"] or crate["name"]),
                "" if holders else "; no copyright line in the package"))
        entries.append((crate, chosen, list(dict.fromkeys(holders)), label, covered))

    # A package without the text of its license takes the plain text most of the others carry.
    for _, chosen, _, label, covered in entries:
        for name in chosen:
            plain = name.split(" WITH ")[0]
            if plain in covered or plain not in MARKERS:
                continue
            candidates = [group for group in groups.values() if group["licenses"] == {plain}]
            if not candidates:
                raise LicenseError("%s: no package carries the text of %s" % (label, plain))
            group = max(candidates, key=lambda group: len(group["users"]))
            if label not in group["users"]:
                group["users"].append(label)

    out = [BANNER, "TRAIL COMMAND LINE AND DAEMON (RUST)", BANNER, "",
           *textwrap.wrap("The Rust trail and traild include the third-party crates listed below, each used under the "
                          "license shown. Copyright and license notices are reproduced as published by each package.", 100),
           "", "", BANNER, "RUST CRATES (%d)" % len(entries), BANNER, "",
           *textwrap.wrap("For crates offering a choice of licenses, the one shown is the one Trail uses. A crate linked on "
                          "one system only says so.", 100), ""]
    for crate, chosen, holders, label, _ in entries:
        line = "* %s - %s - %s" % (label, " AND ".join(chosen), "; ".join(holders))
        if len(crate["platforms"]) < len(TARGETS):
            line += " (%s only)" % ", ".join(crate["platforms"])
        out += textwrap.wrap(line, 100, subsequent_indent="  ", break_long_words=False, break_on_hyphens=False)
    out += ["", "", BANNER, "OTHER SOFTWARE", BANNER, "", OTHER, "", "", BANNER, "LICENSE TEXTS", BANNER, ""]
    # Shared texts first; ties in the order of the list.
    for group in sorted(groups.values(), key=lambda group: -len(group["users"])):
        kind = " and ".join(sorted(group["licenses"], key=PREFERENCE.index)) or "Notice"
        users = group["users"]
        out += ["", RULE, "%s (%s)" % (kind, "%d crates" % len(users) if len(users) > 6 else ", ".join(users)), RULE]
        if len(users) > 6:
            out += [*textwrap.wrap("Applies, with the copyright lines listed above, to: " + ", ".join(users), 100,
                                   break_long_words=False, break_on_hyphens=False), ""]
        out += [group["text"].strip("\n"), ""]
    return "\n".join(out).rstrip("\n") + "\n"


def lock_digest(lock_path=LOCK):
    with open(lock_path, encoding="utf-8") as file:
        blocks = file.read().split("[[package]]")[1:]
    packages = [dict(re.findall(r'^(\w+) = "(.*)"$', block, re.M)) for block in blocks]
    names = sorted("%s %s %s" % (p["name"], p["version"], p.get("checksum", "")) for p in packages if "source" in p)
    return hashlib.sha256("\n".join(names).encode()).hexdigest()


def with_digest(document, digest):
    return document + "\n\n%s\nSOURCE\n%s\n\nGenerated by scripts/generate-rust-licenses.py.\n%s%s\n" % (
        BANNER, BANNER, DIGEST, digest)


def lock_is_current(output=OUTPUT, lock_path=LOCK):
    try:
        with open(output, encoding="utf-8") as file:
            return file.read().rstrip("\n").endswith(DIGEST + lock_digest(lock_path))
    except FileNotFoundError:
        return False


def cargo(*arguments):
    return subprocess.run(["cargo", *arguments], cwd=RUST, check=True, stdout=subprocess.PIPE, encoding="utf-8").stdout


def read_crates():
    selected = [flag for name in BINARIES for flag in ("-p", name)]
    platforms, packages = {}, {}
    for platform, target in TARGETS.items():
        tree = cargo("tree", "--locked", *selected, "-e", "normal", "--prefix", "none", "--target", target, "-f", "{p}")
        for line in tree.splitlines():
            words = line.split()
            # Trail's own crates are the only ones named after it.
            if len(words) > 1 and not words[0].startswith("trail-"):
                platforms.setdefault((words[0], words[1].lstrip("v")), []).append(platform)
        metadata = json.loads(cargo("metadata", "--locked", "--format-version", "1", "--filter-platform", target))
        packages.update({(p["name"], p["version"]): p for p in metadata["packages"]})
    crates = []
    for key in sorted(platforms):
        package = packages[key]
        folder = os.path.dirname(package["manifest_path"])
        try:
            chosen = choose(package["license"] or "")
        except LicenseError as error:
            raise LicenseError("%s %s: %s" % (*key, error)) from None
        texts, declined = package_texts(folder, chosen, package["license_file"])
        crates.append({"name": key[0], "version": key[1], "license": package["license"], "authors": package["authors"],
                       "repository": package["repository"], "platforms": list(dict.fromkeys(platforms[key])),
                       "texts": texts, "declined": declined})
    return crates


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="write nothing; exit 1 if the file is stale")
    mode.add_argument("--check-lock", action="store_true", help="the same from Cargo.lock alone")
    options = parser.parse_args()
    stale = "rust-licenses: rust/THIRD_PARTY_LICENSES.txt is out of date; run scripts/generate-rust-licenses.py"
    if options.check_lock:
        current = lock_is_current()
    else:
        try:
            document = with_digest(describe(read_crates()), lock_digest())
        except LicenseError as error:
            print("rust-licenses: %s" % error, file=sys.stderr)
            return 1
        if not options.check:
            with open(OUTPUT, "w", encoding="utf-8", newline="") as file:
                file.write(document)
            print("rust-licenses: wrote %s" % os.path.relpath(OUTPUT, ROOT))
            return 0
        try:
            with open(OUTPUT, encoding="utf-8", newline="") as file:
                current = file.read() == document
        except FileNotFoundError:
            current = False
    print("rust-licenses: up to date" if current else stale, file=sys.stdout if current else sys.stderr)
    return 0 if current else 1


if __name__ == "__main__":
    sys.exit(main())
