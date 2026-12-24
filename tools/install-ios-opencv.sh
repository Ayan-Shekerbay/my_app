#!/usr/bin/env bash
set -euo pipefail

version='4.12.0'
sha256='86b42c9f141cd9169b91be2fc380b0e556a88a95c98ccc8e7aef8349ab74cf70'
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
vendor="$repo_root/native/ios/vendor"
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT

archive="$scratch/opencv.zip"
curl --fail --silent --show-error --location --retry 3 \
  --output "$archive" "https://github.com/opencv/opencv/releases/download/$version/opencv-$version-ios-framework.zip"
printf '%s  %s\n' "$sha256" "$archive" | shasum -a 256 --check

ditto -x -k "$archive" "$scratch"
framework="$scratch/opencv2.framework/Versions/A"
mkdir -p "$vendor/include/opencv2"
ditto "$framework/Headers" "$vendor/include/opencv2"

# Link the iPhone arm64 archive statically. The source framework has a
# versioned filesystem layout that Xcode does not embed in iOS app bundles.
xcrun lipo "$framework/opencv2" -thin arm64 -output "$vendor/libopencv2.a"
xcrun lipo "$vendor/libopencv2.a" -verify_arch arm64
