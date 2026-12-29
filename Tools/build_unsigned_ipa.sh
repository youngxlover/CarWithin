#!/bin/bash
# Build an unsigned (or ad-hoc signed) iOS IPA of CarWithin on macOS.
# Requires Xcode / xcodebuild and the iPhoneOS SDK.
#
# Usage:
#   ./Tools/build_unsigned_ipa.sh              # no code signature at all
#   ./Tools/build_unsigned_ipa.sh --adhoc      # ad-hoc signature (codesign -s -)
#
# Notes:
#   - A truly unsigned IPA cannot launch on a stock (non-jailbroken) iPhone;
#     use --adhoc, or re-sign the resulting IPA with your own certificate
#     (AltStore / Sideloadly / codesign) before installing.
#   - iOS Screen Mirror mode depends on the embedded ScreenMirror.appex
#     ReplayKit broadcast upload extension. ReplayKit only lists extensions
#     signed with a real Apple development/distribution certificate, so a
#     real-device test of screen mirroring requires proper signing.

set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
build_root="${TDS_CAR_KIT_BUILD_DIR:-$project_root/build/iphoneos}"
configuration="${TDS_CAR_KIT_CONFIGURATION:-Release}"
adhoc=0
if [[ "${1:-}" == "--adhoc" ]]; then adhoc=1; fi

python3 "$project_root/Tools/generate_project.py"

signing_args=(CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO)
if [[ "$adhoc" == 1 ]]; then
  signing_args=(CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES)
fi

xcodebuild -project "$project_root/TDSCarKit.xcodeproj" -scheme TDSCarKit \
  -configuration "$configuration" -destination 'generic/platform=iOS' \
  -derivedDataPath "$build_root" "${signing_args[@]}" build

app_path="$build_root/Build/Products/$configuration-iphoneos/TDSCarKit.app"
if [[ ! -d "$app_path" ]]; then
  echo "Expected app bundle not found: $app_path" >&2
  exit 1
fi

ipa_dir="$project_root/build/ipa"
rm -rf "$ipa_dir/Payload"
mkdir -p "$ipa_dir/Payload"
cp -R "$app_path" "$ipa_dir/Payload/TDSCarKit.app"

suffix="unsigned"
if [[ "$adhoc" == 1 ]]; then suffix="adhoc"; fi
ipa_path="$ipa_dir/TDSCarKit-$suffix.ipa"
(cd "$ipa_dir" && zip -qry "$ipa_path" Payload)

printf '\nBuilt IPA: %s\n' "$ipa_path"
printf 'Embedded extensions:\n'
find "$ipa_dir/Payload/TDSCarKit.app/PlugIns" -maxdepth 1 -name '*.appex' -print 2>/dev/null || true
