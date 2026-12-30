#!/bin/sh
set -eu
cd "$(dirname "$0")"
mkdir -p .build
swiftc -module-cache-path .build/modules Sources/Codex.swift Sources/TokenMonth.swift Sources/Network.swift Sources/Monitor.swift Tests/Checks.swift -o .build/checks
.build/checks
