#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
xcodebuild -version
xcodegen generate
mkdir -p build/artifacts
xcodebuild -project DriveCheck.xcodeproj -scheme DriveCheck -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath "$PWD/build/DerivedData" \
  CODE_SIGNING_ALLOWED=NO build 2>&1 | tee build/xcodebuild.log
stage=$(mktemp -d "$PWD/build/package.XXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/Payload"
app="$stage/Payload/DriveCheck.app"
ditto build/DerivedData/Build/Products/Release-iphoneos/DriveCheck.app "$app"
number=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$app/Info.plist")
[[ "$number" =~ ^[0-9]+$ ]]
[[ -x "$app/DriveCheck" && ! -e "$app/embedded.mobileprovision" && ! -e "$app/_CodeSignature" ]]
ipa="DriveCheck-$number.ipa"
ditto -c -k --keepParent "$stage/Payload" "$stage/$ipa"
unzip -tq "$stage/$ipa"
mv "$stage/$ipa" "build/artifacts/$ipa"
shasum -a 256 "build/artifacts/$ipa"
