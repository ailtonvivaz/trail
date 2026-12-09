#!/usr/bin/env python3
"""Generate Trail's credits from THIRD_PARTY_LICENSES.txt: Credits.rtf (Trail Desktop's bundle, CLI/DMG)
and Apps/Shared/Acknowledgments.json (the Acknowledgments screens of Trail Desktop and Trail Remote).

Deterministic, stdlib only.

  generate-credits.py            write the .rtf and the .json
  generate-credits.py --check    write nothing; exit 1 if either committed output is stale

Input structure (THIRD_PARTY_LICENSES.txt):
  * 100x '=' / TITLE / 100x '='      section banner  -> bold 11pt heading (sentence case)
  * 100x '-' / title / 100x '-'      sub-header      -> bold heading, followed by a verbatim block
  * '* ' lines (+ indented wraps)    bullet, wrapped lines joined with one space
  * other text, blank-separated      paragraph, wrapped lines joined with one space
  * everything after a sub-header    verbatim Menlo block until the next banner/sub-header

Acknowledgments.json: { intro, groups: [{title, items: [{name, detail}], notes}], licenseTexts: [{title, text}] }.
A banner with sub-headers contributes licenseTexts (sub-header = title, verbatim block = text); any other
banner after the first is a group (bullet = item, name = text before the first " - ", detail = the rest;
bullet without " - " and
paragraphs = notes). Text of the first banner is the intro. Nothing in the .txt is dropped.
"""
import argparse
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
NEXT = os.path.dirname(HERE)
DEFAULT_INPUT = os.path.join(NEXT, "THIRD_PARTY_LICENSES.txt")
DEFAULT_OUTPUT = os.path.join(NEXT, "Apps", "TrailDesktop", "Resources", "Credits.rtf")
DEFAULT_JSON = os.path.join(NEXT, "Apps", "Shared", "Acknowledgments.json")

BANNER = "=" * 100
RULE = "-" * 100
# Words that stay as written in the txt when a banner title goes to sentence case.
KEEP_UPPER = {"NOTICE"}

HEADER = "{\\rtf1\\ansi\\ansicpg1252\\deff0{\\fonttbl{\\f0\\fswiss Helvetica;}{\\f1\\fmodern Menlo;}}\\f0\\fs18\\sa80\n"


def esc(text):
    out = []
    for ch in text:
        if ch in "\\{}":
            out.append("\\" + ch)
        elif ord(ch) > 126:
            code = ord(ch)
            if code > 0xFFFF:
                code -= 0x10000
                hi, lo = 0xD800 + (code >> 10), 0xDC00 + (code & 0x3FF)
                out.append("\\u%d?\\u%d?" % (hi - 0x10000, lo - 0x10000))
            else:
                out.append("\\u%d?" % (code - 0x10000 if code > 32767 else code))
        else:
            out.append(ch)
    return "".join(out)


def sentence_case(title):
    words = title.split(" ")
    out = []
    for i, w in enumerate(words):
        if w in KEEP_UPPER:
            out.append(w)
        elif i == 0:
            out.append(w[:1].upper() + w[1:].lower())
        else:
            out.append(w.lower())
    return " ".join(out)


def join_wrapped(parts):
    """Join wrapped lines with one space; a word broken after a hyphen (URL or name) is rejoined without one."""
    text = parts[0]
    for nxt in parts[1:]:
        last = text.rsplit(" ", 1)[-1]
        text += nxt if (len(last) > 1 and last.endswith("-")) else " " + nxt
    return text


def heading(title):
    return "\\pard\\sb200\\b\\fs22 %s\\b0\\fs18\\par\n" % esc(title)


def subheading(title):
    return "\\pard\\sb160\\b %s\\b0\\par\n" % esc(title)


def verbatim(lines):
    while lines and not lines[-1].strip():
        lines = lines[:-1]
    while lines and not lines[0].strip():
        lines = lines[1:]
    body = "\\line\n".join(esc(l) for l in lines)
    return "\\pard\\f1\\fs14 %s\\f0\\fs18\\par\n" % body


def generate(text):
    lines = text.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    out = [HEADER]
    i, n = 0, len(lines)
    mode = "flow"  # flow | verbatim
    block = []
    para = []
    bullet = None

    def flush_flow():
        nonlocal para, bullet
        if bullet is not None:
            out.append("\\pard\\li280\\fi-180 \\u8226? %s\\par\n" % esc(join_wrapped(bullet)))
            bullet = None
        if para:
            out.append("\\pard %s\\par\n" % esc(join_wrapped(para)))
            para = []

    def flush_block():
        nonlocal block
        if block:
            out.append(verbatim(block))
            block = []

    while i < n:
        line = lines[i]
        if line == BANNER and i + 2 < n and lines[i + 2] == BANNER:
            flush_flow(); flush_block()
            out.append(heading(sentence_case(lines[i + 1].strip())))
            mode = "flow"
            i += 3
            continue
        if line == RULE and i + 2 < n and lines[i + 2] == RULE:
            flush_flow(); flush_block()
            out.append(subheading(lines[i + 1]))
            mode = "verbatim"
            i += 3
            continue
        if mode == "verbatim":
            block.append(line)
        elif not line.strip():
            flush_flow()
        elif line.startswith("* "):
            flush_flow()
            bullet = [line[2:].rstrip()]
        elif bullet is not None and line.startswith("  "):
            bullet.append(line.strip())
        else:
            if bullet is not None:
                flush_flow()
            para.append(line.strip())
        i += 1
    flush_flow(); flush_block()
    out.append("}\n")
    return "".join(out)


def structure(text):
    """The same walk as generate(), into the structured form the Acknowledgments screens read."""
    lines = text.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    intro = []
    groups = []
    licenses = []
    section = None  # the open banner: {"title", "items", "notes", "licenses"}
    bullet = None
    para = []
    block = None  # [title, lines] while inside a sub-header

    def flush_flow():
        nonlocal bullet, para
        if bullet is not None:
            text_ = join_wrapped(bullet)
            name, sep, detail = text_.partition(" - ")
            if section is None:
                # Before the first banner there is no group to hold it: it reads with the intro.
                intro.append(text_)
            elif sep:
                section["items"].append({"name": name, "detail": detail})
            else:
                # A bullet with no " - license" is a statement about the group (DeviceKit frames are not
                # distributed), not a component: it reads as a note, never as a bold component name.
                section["notes"].append(text_)
            bullet = None
        if para:
            joined = join_wrapped(para)
            if section is None:
                intro.append(joined)
            else:
                section["notes"].append(joined)
            para = []

    def flush_block():
        nonlocal block
        if block:
            body = block[1]
            while body and not body[-1].strip():
                body = body[:-1]
            while body and not body[0].strip():
                body = body[1:]
            licenses.append({"title": block[0], "text": "\n".join(body)})
            block = None

    def close_section():
        flush_flow(); flush_block()
        if section is not None and (section["items"] or section["notes"]):
            groups.append({"title": section["title"], "items": section["items"], "notes": section["notes"]})

    i, n = 0, len(lines)
    while i < n:
        line = lines[i]
        if line == BANNER and i + 2 < n and lines[i + 2] == BANNER:
            close_section()
            section = {"title": sentence_case(lines[i + 1].strip()), "items": [], "notes": []}
            i += 3
            if not intro and not groups and not licenses and section["title"] == "Trail":
                section = None  # the first banner carries the intro
            continue
        if line == RULE and i + 2 < n and lines[i + 2] == RULE:
            flush_flow(); flush_block()
            if section is not None and (section["items"] or section["notes"]):
                raise ValueError("banner %r mixes bullets and sub-headers" % section["title"])
            block = [lines[i + 1], []]
            i += 3
            continue
        if block is not None:
            block[1].append(line)
        elif not line.strip():
            flush_flow()
        elif line.startswith("* "):
            flush_flow()
            bullet = [line[2:].rstrip()]
        elif bullet is not None and line.startswith("  "):
            bullet.append(line.strip())
        else:
            if bullet is not None:
                flush_flow()
            para.append(line.strip())
        i += 1
    close_section()
    groups = [g if g["notes"] else {"title": g["title"], "items": g["items"]} for g in groups]
    return {"intro": " ".join(intro), "groups": groups, "licenseTexts": licenses}


def render_json(text):
    return json.dumps(structure(text), ensure_ascii=False, indent=2) + "\n"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--input", default=DEFAULT_INPUT)
    ap.add_argument("--output", default=DEFAULT_OUTPUT)
    ap.add_argument("--json-output", default=DEFAULT_JSON)
    ap.add_argument("--check", action="store_true", help="write nothing; exit 1 if the .rtf or the .json is stale")
    args = ap.parse_args()

    with open(args.input, encoding="utf-8") as f:
        source = f.read()
    outputs = [(args.output, generate(source), "ascii"), (args.json_output, render_json(source), "utf-8")]

    if args.check:
        stale = False
        for path, expected, encoding in outputs:
            try:
                with open(path, encoding=encoding, newline="") as f:
                    current = f.read()
            except FileNotFoundError:
                current = None
            if current != expected:
                print("credits: %s is out of date with %s; run scripts/generate-credits.py"
                      % (os.path.relpath(path, NEXT), os.path.relpath(args.input, NEXT)), file=sys.stderr)
                stale = True
        if stale:
            return 1
        print("credits: up to date")
        return 0

    for path, content, encoding in outputs:
        os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
        with open(path, "w", encoding=encoding, newline="") as f:
            f.write(content)
        print("credits: wrote %s" % path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
