#!/bin/bash
set -euo pipefail
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O DriveCheck/Engine.swift Tests/main.swift -o "$out/check"
"$out/check"
