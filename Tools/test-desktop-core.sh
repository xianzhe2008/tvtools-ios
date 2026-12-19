#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
output="$(mktemp -d)"
trap 'rm -rf "$output"' EXIT
swiftc -swift-version 5 TVTools/Models/DesktopCore.swift TVTools/Models/UpdateFeed.swift Tests/DesktopCoreTests.swift -o "$output/desktop-core-tests"
"$output/desktop-core-tests"
