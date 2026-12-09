#!/usr/bin/env bash
# openapi-partition-gate.sh — guards the TrailCoreAPI / TrailAPITypes partition.
#
# Every schema generated in TrailCoreAPI must be a typealias (typeOverrides) in TrailAPITypes, or the
# type is generated twice and silently duplicated.
#
# Usage:
#   --list-core-schemas                    the `filter.schemas` of TrailCoreAPI's generator config.
#   --list-generated-core-schemas <Types.swift>
#       every schema TrailCoreAPI really generates (the filter pulls in transitive references):
#       "<OpenAPI name> <Swift name> <Swift.X when the schema is a typealias to a Swift type, else ->".
#   --check [Types.swift]                  compares that list with TrailAPITypes' typeOverrides; fails on any
#       missing or extra entry. Types.swift defaults to the one the build plugin wrote for TrailCoreAPI.
#
# --list-core-schemas details:
#   Prints the Swift-idiomatic type names (as swift-openapi-generator's idiomatic strategy names them,
#   e.g. DeviceListResponse stays, ScreenStreamOpen stays), one per line. Schema names in the contract
#   are already UpperCamelCase, so the idiomatic name equals the schema name.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
config="$root/Sources/Core/TrailCoreAPI/openapi-generator-config.yaml"

list_core_schemas() {
    # Items of the `schemas:` list under `filter:`.
    awk '
        /^filter:/ { infilter = 1; next }
        infilter && /^  schemas:/ { inschemas = 1; next }
        infilter && /^  [a-zA-Z]+:/ { inschemas = 0; next }
        /^[^ ]/ { infilter = 0; inschemas = 0 }
        inschemas && /^    - / { sub(/^    - /, ""); print }
    ' "$config"
}

list_generated_core_schemas() {
    awk '
        /^        \/\/\/ - Remark: Generated from `#\/components\/schemas\/[^\/`]*`\.$/ {
            name = $0; sub(/.*schemas\//, "", name); sub(/`\..*/, "", name)
            while ((getline line) > 0) {
                if (line ~ /^        (@frozen )?package (struct|enum|typealias) /) {
                    sub(/@frozen /, "", line); split(line, f, " "); swift = f[3]; sub(/[:{=].*/, "", swift)
                    alias = "-"
                    if (f[2] == "typealias" && line ~ /= Swift\./) { alias = line; sub(/.*= /, "", alias) }
                    print name, swift, alias
                    break
                }
            }
        }
    ' "$1"
}

api_types_overrides() {
    # "<schema> <value>" lines of typeOverrides.schemas in the TrailAPITypes config.
    awk '
        /^typeOverrides:/ { io = 1; next }
        io && /^  schemas:/ { is = 1; next }
        io && /^  [a-zA-Z]+:/ { is = 0; next }
        /^[^ ]/ { io = 0; is = 0 }
        is && /^    [A-Za-z0-9_]+: / { k = $1; sub(/:$/, "", k); print k, $2 }
    ' "$root/Sources/Core/TrailAPITypes/openapi-generator-config.yaml"
}

check() {
    local types="${1:-$(ls "$root"/.build/plugins/outputs/*/TrailCoreAPI/destination/OpenAPIGenerator/GeneratedSources/Types.swift 2>/dev/null | head -1)}"
    [ -f "$types" ] || { echo "no generated TrailCoreAPI Types.swift (build first)" >&2; exit 2; }
    local expected actual
    expected="$(list_generated_core_schemas "$types" | while read -r name swift alias; do
        if [ "$alias" = "-" ]; then echo "$name TrailCoreAPI.Components.Schemas.$swift"; else echo "$name $alias"; fi
    done | sort)"
    actual="$(api_types_overrides | sort)"
    if diff <(echo "$expected") <(echo "$actual") >/dev/null; then
        echo "partition gate: ok ($(echo "$expected" | wc -l | tr -d ' ') overrides)"
    else
        echo "partition gate: FAILED (< expected from TrailCoreAPI, > in TrailAPITypes)" >&2
        diff <(echo "$expected") <(echo "$actual") >&2 || true
        exit 1
    fi
}

case "${1:-}" in
    --list-core-schemas) list_core_schemas ;;
    --list-generated-core-schemas) list_generated_core_schemas "${2:?Types.swift path}" ;;
    --check) check "${2:-}" ;;
    *) echo "usage: $(basename "$0") --list-core-schemas | --list-generated-core-schemas <Types.swift> | --check [Types.swift]" >&2; exit 2 ;;
esac
