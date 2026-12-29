#!/bin/sh
set -eu
cd "$(dirname "$0")"
app=CodexLimit.app/Contents
mkdir -p .build "$app/MacOS" "$app/Resources"
swiftc -module-cache-path .build/modules -target "$(uname -m)-apple-macosx14.0" -O Sources/*.swift -o "$app/MacOS/CodexLimit"
cp Resources/Info.plist "$app/Info.plist"
swift -module-cache-path .build/modules Resources/Icon.swift
codesign --force --sign - CodexLimit.app
codesign --verify --strict CodexLimit.app
