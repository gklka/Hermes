#!/bin/sh
# Builds Release, installs it to /Applications and relaunches it. Siri and Shortcuts need a
# team-signed app, and only one registered copy, so the build folder copies are unregistered.
# Signing is automatic: Xcode makes the provisioning profile (-allowProvisioningUpdates), which
# communication notifications need.
set -e
cd "$(dirname "$0")/.."
: "${DEVELOPER_DIR:=/Applications/Xcode.app/Contents/Developer}"
export DEVELOPER_DIR
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

# By default build only for this Mac (fast). UNIVERSAL=1 builds a universal arm64 + x86_64 app
# (for releases, so Intel Macs can run it) by targeting a generic macOS destination.
if [ -n "$UNIVERSAL" ]; then
	DESTINATION="generic/platform=macOS"
else
	DESTINATION="platform=macOS,arch=$(uname -m)"
fi
mkdir -p build
# Signing: by default Xcode's automatic signing with your team. ADHOC=1 signs ad hoc ("Sign to
# Run Locally"): no Apple account or provisioning profile, for running only on this Mac. The
# communication-notification entitlement requires a profile, so only the ad-hoc copy omits it.
if [ -n "$ADHOC" ]; then
    ADHOC_ENTITLEMENTS="$PWD/build/Hermes-adhoc.entitlements"
    cp Support/Hermes.entitlements "$ADHOC_ENTITLEMENTS"
    plutil -remove 'com\.apple\.developer\.usernotifications\.communication' "$ADHOC_ENTITLEMENTS"
    set -- CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
        "HERMES_CODE_SIGN_ENTITLEMENTS=$ADHOC_ENTITLEMENTS"
else
    set -- -allowProvisioningUpdates
fi
# Check xcodebuild's status directly so a failed build cannot install an old app.
if xcodebuild -project Hermes.xcodeproj -scheme Hermes -configuration Release \
    -destination "$DESTINATION" \
    -derivedDataPath build/DerivedData "$@" build > build/xcodebuild.log 2>&1; then
    grep -E "\*\* BUILD" build/xcodebuild.log || true
else
    STATUS=$?
    echo "Build failed (exit $STATUS). Last lines of build/xcodebuild.log:"
    tail -40 build/xcodebuild.log
    exit "$STATUS"
fi
BUILT=build/DerivedData/Build/Products/Release/Hermes.app
codesign --verify --strict "$BUILT"

INSTALL_SOURCE=$BUILT
# Ad hoc signatures have no Team ID, so library validation rejects the embedded Sparkle framework.
# Apply the exception to the local install copy, keeping Xcode's build and archive signatures intact.
if codesign -dv "$BUILT" 2>&1 | grep -qx 'Signature=adhoc'; then
    STAGING=$(mktemp -d "${TMPDIR:-/tmp}/hermes-install.XXXXXXXX")
    trap 'rm -rf "$STAGING"' EXIT
    INSTALL_SOURCE="$STAGING/Hermes.app"
    ENTITLEMENTS="$STAGING/Hermes.entitlements"
    ditto "$BUILT" "$INSTALL_SOURCE"
    codesign -d --entitlements - --xml "$INSTALL_SOURCE" > "$ENTITLEMENTS"
    plutil -replace 'com\.apple\.security\.cs\.disable-library-validation' -bool YES "$ENTITLEMENTS"
    codesign --force --sign - --preserve-metadata=identifier,flags,runtime \
        --entitlements "$ENTITLEMENTS" --generate-entitlement-der "$INSTALL_SOURCE"
    codesign --verify --deep --strict "$INSTALL_SOURCE"
fi

pkill -x Hermes && sleep 1 || true
# The app used to be called MessengerMac: that copy goes (Hermes takes over its data at launch).
if [ -d /Applications/MessengerMac.app ]; then
    pkill -x MessengerMac && sleep 1 || true
    "$LSREGISTER" -u /Applications/MessengerMac.app 2>/dev/null || true
    rm -rf /Applications/MessengerMac.app
fi
rm -rf /Applications/Hermes.app
ditto "$INSTALL_SOURCE" /Applications/Hermes.app
for copy in build/DerivedData/Build/Products/*/Hermes.app; do
    "$LSREGISTER" -u "$copy" 2>/dev/null || true
done
"$LSREGISTER" -f /Applications/Hermes.app
# QUIET=1 relaunches in the background without stealing focus (for development, so a relaunch
# doesn't interrupt what you're doing on the machine).
# CACHE_ENCRYPTED_HISTORY=1 also starts the cache on this launch.
if [ -n "$CACHE_ENCRYPTED_HISTORY" ]; then
    open -g /Applications/Hermes.app --args -QuietLaunch YES -CacheEncryptedHistoryOnLaunch YES
elif [ -n "$QUIET" ]; then
    open -g /Applications/Hermes.app --args -QuietLaunch YES
else
    open /Applications/Hermes.app
fi
# Siri keeps the app's old actions until its daemon restarts (launchd starts it again).
killall intelligenceflowd 2>/dev/null || true
