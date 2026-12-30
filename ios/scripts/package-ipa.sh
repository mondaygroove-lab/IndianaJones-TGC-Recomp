#!/bin/bash
# Packages the last Xcode build (Debug-iphoneos) as an IPA for re-signing, with the app binary stamped as built with the iOS 27.2
# SDK (as the DOOM and Wolfenstein iOS ports' "sdk27.2" IPAs): Xcode 26.6's SDK predates the iPhone Duo, which otherwise runs the
# app in a letterboxed "not optimized" compatibility window. The IPA is unsigned: the ad-hoc signature `make app` left is removed.
# An unsigned app carries no entitlements: whoever signs it adds increased-memory-limit and extended-virtual-addressing
# (ios/app/TheGreatCircle.entitlements).
# usage: ios/scripts/package-ipa.sh <output.ipa> [app]     (from the repository's top folder; app: what `make app PLATFORM=ios` built)
set -euo pipefail
OUT="$1"; [[ "$OUT" == /* ]] || OUT="$(pwd)/$OUT"
APP="${2:-}"
[[ -n "$APP" ]] || APP=$(ls -dt ~/Library/Developer/Xcode/DerivedData/TheGreatCircle-*/Build/Products/Debug-iphoneos/TheGreatCircle.app | head -1)
S=$(mktemp -d); mkdir -p "$S/Payload"; ditto "$APP" "$S/Payload/TheGreatCircle.app"
B="$S/Payload/TheGreatCircle.app/$(plutil -extract CFBundleExecutable raw "$APP/Info.plist")"
# Game Mode by its iOS 26 name too (the framework's Info.plist has only the older GCSupportsGameMode)
plutil -replace LSSupportsGameMode -bool true "$S/Payload/TheGreatCircle.app/Info.plist"
codesign --remove-signature "$B"; rm -rf "$S/Payload/TheGreatCircle.app/_CodeSignature" "$S/Payload/TheGreatCircle.app/embedded.mobileprovision"
vtool -set-build-version ios 26.0 27.2 -tool ld 1267.0 -replace -output "$B.new" "$B"; mv "$B.new" "$B"; chmod +x "$B"
if otool -l "$B" | grep -q LC_CODE_SIGNATURE; then echo "package-ipa.sh: the app is still signed"; rm -rf "$S"; exit 1; fi
rm -f "$OUT"; (cd "$S" && ditto -c -k --sequesterRsrc --keepParent Payload "$OUT")
rm -rf "$S"
echo "wrote $OUT ($(( $(stat -f %z "$OUT") / 1048576 )) MB), sdk stamp 27.2, unsigned"
