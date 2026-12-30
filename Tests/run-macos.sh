#!/bin/bash
set -euo pipefail

# AltStore links this library through its Xcode workspace. Standalone SwiftPM
# tests need the same library, built for the architecture running XCTest.
cd "$(dirname "$0")/.."
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/AltSignTests.XXXXXXXX")
trap 'rm -r "$build_dir"' EXIT
arch=$(uname -m)
triple=$(xcrun swiftc -print-target-info | plutil -extract target.triple raw -o - -)
jobs=${JOBS:-3}

xcrun xcodebuild -quiet -project Dependencies/corecrypto/corecrypto.xcodeproj \
    -target corecrypto_static -configuration Release -sdk macosx -jobs "$jobs" \
    SYMROOT="$build_dir/Products" OBJROOT="$build_dir/Intermediates" \
    ARCHS="$arch" BUILD_VARIANTS=normal ONLY_ACTIVE_ARCH=YES \
    CODE_SIGNING_ALLOWED=NO RUN_CLANG_STATIC_ANALYZER=NO build

xcrun swift test --jobs "$jobs" --scratch-path "$build_dir/SwiftPM" \
    --triple "$triple" \
    -Xlinker "$build_dir/Products/Release/libcorecrypto_static.a" "$@"
