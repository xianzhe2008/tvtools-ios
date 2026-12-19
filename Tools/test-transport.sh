#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
output="$(mktemp -d)"
trap 'rm -rf "$output"' EXIT
swiftc -swift-version 5 TVTools/ADBClient.swift TVTools/Models/DesktopCore.swift Tests/TransportReset.swift -o "$output/transport"
python3 Tools/test_transport.py "$output/transport"
