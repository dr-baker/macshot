#!/bin/bash
# Build the real editor in a private source copy and drive it through the
# #497 workflows: Select tool, editing past the canvas edge, measure scale,
# and .macshot projects. Renders only the probe's own windows to PNGs.
# Runs sandboxed with the shipping entitlements; touches no real preferences,
# history or captures (separate bundle id and container).
set -euo pipefail
cd "$(dirname "$0")/.."
probe_directory=$(mktemp -d "${TMPDIR:-/tmp}/macshot-workflows-probe.XXXXXX")
cp -R macshot macshotOCRService macshot.xcodeproj LICENSE NOTICE.md ThirdPartyLicenses "$probe_directory/"
cp scripts/probe-annotation-workflows.swift "$probe_directory/macshot/main.swift"
echo "PROBE DIRECTORY: $probe_directory"
xcodebuild -project "$probe_directory/macshot.xcodeproj" -scheme macshot -configuration "${CONFIGURATION:-Release}" \
  -derivedDataPath "$probe_directory/build" -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
  MACSHOT_BUNDLE_IDENTIFIER=com.macshot.workflows-probe \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) OFFLINE' \
  build > "$probe_directory/build.log" 2>&1 || { grep -E "error:" "$probe_directory/build.log" | head -20; exit 1; }
probe_bundle="$probe_directory/build/Build/Products/${CONFIGURATION:-Release}/Macshot Pro.app"
codesign --force --sign - --entitlements "$probe_directory/macshot/macshot.entitlements" "$probe_bundle"
echo "PROBE APP: $probe_bundle"
open -n -W --stdout "$probe_directory/run.log" --stderr "$probe_directory/run.err" "$probe_bundle"
cat "$probe_directory/run.log"
echo "OUTPUT: $HOME/Library/Containers/com.macshot.workflows-probe/Data/Library/Application Support/annotation-workflows-probe"
[[ $(tail -n 1 "$probe_directory/run.log") == "DONE failures=0" ]]
