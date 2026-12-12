"""Check that the libraries and shipped executables use the same SwiftPM pins."""

import json
from pathlib import Path
import re
import sys


def pins(document, name):
    entries = document.get("pins") if isinstance(document, dict) else None
    if not isinstance(entries, list) or not entries:
        raise ValueError(f"{name} needs a nonempty list of pins")

    result = {}
    for index, pin in enumerate(entries):
        identity = pin.get("identity") if isinstance(pin, dict) else None
        if not isinstance(identity, str) or not re.fullmatch(r"[a-z0-9][a-z0-9._-]*", identity):
            raise ValueError(f"{name} has an invalid identity at pins[{index}]")
        if identity in result:
            raise ValueError(f"{name} has duplicate pins for {identity}")

        state = pin.get("state")
        if not isinstance(state, dict):
            raise ValueError(f"{name} needs a state for {identity}")
        fields = {"kind": pin.get("kind"), "location": pin.get("location"),
                  "version": state.get("version"), "revision": state.get("revision")}
        for field, pattern in (
            ("kind", r"(?:remote|local)SourceControl"),
            ("location", r"\S+/[^/\s]+"),
            ("version", r"[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?"),
            ("revision", r"[0-9a-f]{40}"),
        ):
            if not isinstance(fields[field], str) or not re.fullmatch(pattern, fields[field]):
                raise ValueError(f"{name} has an invalid {field} for {identity}")
        fields["location"] = fields["location"].removesuffix(".git")
        result[identity] = fields
    return result


def check(root, executables):
    # Each manifest has its own originHash. Compare the resolved dependencies only.
    left = pins(root, "Package.resolved")
    right = pins(executables, "Executables/Package.resolved")
    differences = []
    for identity in sorted(left.keys() | right.keys()):
        if identity not in left:
            differences.append(f"{identity} missing from Package.resolved")
        elif identity not in right:
            differences.append(f"{identity} missing from Executables/Package.resolved")
        elif left[identity] != right[identity]:
            changed = [key for key, value in left[identity].items() if right[identity][key] != value]
            differences.append(f"{identity} differs in {', '.join(changed)}")
    if differences:
        raise ValueError("Align Package.resolved and Executables/Package.resolved\n" + "\n".join(differences))
    return len(left)


def read(path):
    try:
        return json.loads(Path(path).read_bytes())
    except ValueError as error:
        raise ValueError(f"Cannot parse {path} ({error})") from error


if __name__ == "__main__":
    try:
        count = check(read("Package.resolved"), read("Executables/Package.resolved"))
    except (OSError, ValueError) as error:
        sys.exit(str(error))
    print(f"Both packages use the same {count} SwiftPM pins.")
