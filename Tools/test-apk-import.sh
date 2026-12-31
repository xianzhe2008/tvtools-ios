#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
output="$(mktemp -d)"
trap 'rm -rf "$output"' EXIT
python3 Tools/apk_import_fixtures.py "$output/fixtures"
swiftc -swift-version 5 TVTools/APKImport.swift TVTools/APKFolder.swift Tools/APKImportTests.swift -o "$output/apk-import-tests"
"$output/apk-import-tests" "$output/fixtures"
