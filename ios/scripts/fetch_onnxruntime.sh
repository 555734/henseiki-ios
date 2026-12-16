#!/bin/bash
# Fetches the official ONNX Runtime iOS framework from Microsoft's NuGet package into ios/Vendor.
# Microsoft removed its Swift package repository, so the framework now comes from the NuGet package
# (the same 1.31.1 release the Android app uses). Both downloads are checked against fixed SHA-256 values.
# xcodegen runs this before generating the project (options.preGenCommand in project.yml).
set -euo pipefail
VERSION=1.31.1
NUPKG_SHA256=6871ccbc97f3d5bdb4095a1dcec33aa78d56f6ed8de5980ef5fa1d9f2e7c679a
FRAMEWORK_ZIP_SHA256=d871ff5f3fa0beef014d5baff965ac6ba5c2724d37b2de2d738d8bc78fcca3a4

cd "$(dirname "$0")/.."
TARGET=Vendor/onnxruntime.xcframework
STAMP=Vendor/onnxruntime.version
if [ -d "$TARGET" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$VERSION $FRAMEWORK_ZIP_SHA256" ]; then
  exit 0
fi

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
curl -fsSL --retry 3 -o "$WORK/ort.nupkg" \
  "https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/$VERSION/microsoft.ml.onnxruntime.$VERSION.nupkg"
[ "$(sha256 "$WORK/ort.nupkg")" = "$NUPKG_SHA256" ] || { echo "ONNX Runtime package checksum mismatch" >&2; exit 1; }
unzip -q -o "$WORK/ort.nupkg" runtimes/ios/native/onnxruntime.xcframework.zip LICENSE ThirdPartyNotices.txt -d "$WORK"
[ "$(sha256 "$WORK/runtimes/ios/native/onnxruntime.xcframework.zip")" = "$FRAMEWORK_ZIP_SHA256" ] \
  || { echo "ONNX Runtime framework checksum mismatch" >&2; exit 1; }
rm -rf "$TARGET" && mkdir -p Vendor
unzip -q -o "$WORK/runtimes/ios/native/onnxruntime.xcframework.zip" -d Vendor
cp "$WORK/LICENSE" Vendor/onnxruntime-LICENSE.txt
cp "$WORK/ThirdPartyNotices.txt" Vendor/onnxruntime-ThirdPartyNotices.txt
echo "$VERSION $FRAMEWORK_ZIP_SHA256" > "$STAMP"
