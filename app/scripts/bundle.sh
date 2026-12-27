#!/bin/sh
# Build OpenSkyDiver.app and FixtureApp.app into app/build/.
#
#   scripts/bundle.sh                          release build (auto-uses "Skydrift Dev" cert if present, else ad-hoc)
#   SKYDRIFT_CONFIG=debug scripts/bundle.sh debug build (faster, smaller disk use)
#   SKYDRIFT_SIGN_ID="Skydrift Dev" scripts/bundle.sh
#                                              sign with persistent self-signed cert (no --timestamp)
#   SKYDRIFT_SIGN_ID="Developer ID Application: Name (TEAMID)" scripts/bundle.sh
#                                              Developer ID signature with hardened runtime
#                                              and a secure timestamp (ready to notarize)
#   SKYDRIFT_SIGN_ID="-" scripts/bundle.sh  force ad-hoc signature
#   SKYDRIFT_STANDALONE=1 scripts/bundle.sh put Python and the brain inside the app (dmg.sh does this)
#
# Notarization is a separate, manual step (xcrun notarytool); this script never
# uploads anything.
set -eu
cd "$(dirname "$0")/.."

# macOS 27.2 Command Line Tools ship a SwiftUI SDK that references SwiftUIMacros
# (@State) without shipping the SwiftUIMacros compiler plugin. Fall back to
# MacOSX26.5.sdk when the active toolchain lacks SwiftUIMacros.
if [ -z "${SDKROOT:-}" ]; then
  ACTIVE_SDK="$(xcrun --show-sdk-path 2>/dev/null || true)"
  DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
  if [ -n "$ACTIVE_SDK" ] \
    && [ ! -e "$DEV_DIR/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib" ] \
    && [ ! -e "$DEV_DIR/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins/SwiftUIMacros" ] \
    && grep -q 'StateMacro' "$ACTIVE_SDK/System/Library/Frameworks/SwiftUICore.framework/Versions/A/Modules/SwiftUICore.swiftmodule/"*.swiftinterface 2>/dev/null \
    && [ -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]; then
    export SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
    echo "==> Using SDKROOT=$SDKROOT (active CLT SDK lacks SwiftUIMacros)"
  fi
fi

CONFIG="${SKYDRIFT_CONFIG:-release}"
SIGN_ID="${SKYDRIFT_SIGN_ID:-$(sh scripts/installed-identity.sh)}"
OUT="${SKYDRIFT_BUILD_OUT:-build}"

# Auto-pick persistent local dev cert when present so TCC permissions survive rebuilds.
if [ -z "$SIGN_ID" ]; then
  if security find-identity -v -p codesigning 2>/dev/null | grep -Fq '"Skydrift Dev"'; then
    SIGN_ID="Skydrift Dev"
  fi
fi

use_timestamp() {
  if [ "${SKYDRIFT_TIMESTAMP:-}" = "1" ]; then
    return 0
  fi
  case "$1" in
    "Developer ID "*|"Apple Development"*|"Apple Distribution"*) return 0 ;;
    *) return 1 ;;
  esac
}

# In a subshell: sh has one set of variables, and `ents` here replaced the app's own.
sign_item() (
  target="$1"
  ents="${2:-}"
  if [ -n "$SIGN_ID" ] && [ "$SIGN_ID" != "-" ]; then
    if use_timestamp "$SIGN_ID"; then
      if [ -n "$ents" ]; then
        codesign --force --options runtime --timestamp --entitlements "$ents" --sign "$SIGN_ID" "$target"
      else
        codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$target"
      fi
    else
      if [ -n "$ents" ]; then
        codesign --force --options runtime --entitlements "$ents" --sign "$SIGN_ID" "$target"
      else
        codesign --force --options runtime --sign "$SIGN_ID" "$target"
      fi
    fi
  else
    if [ -n "$ents" ]; then
      codesign --force --options runtime --entitlements "$ents" --sign - "$target"
    else
      codesign --force --options runtime --sign - "$target"
    fi
  fi
)

echo "==> swift build -c $CONFIG (SkydriftApp, FixtureApp, skydrift-client)"
scripts/swiftpm.sh build -c "$CONFIG" --product SkydriftApp
scripts/swiftpm.sh build -c "$CONFIG" --product FixtureApp
scripts/swiftpm.sh build -c "$CONFIG" --product skydrift-client
BIN="$(scripts/swiftpm.sh build -c "$CONFIG" --show-bin-path)"

make_app() {
  name="$1"; exe="$2"; plist="$3"; ents="$4"; icon="${5:-}"
  app="$stage/$name.app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  cp "$BIN/$exe" "$app/Contents/MacOS/$name"
  if [ "$CONFIG" = release ]; then strip -S "$app/Contents/MacOS/$name"; fi  # debug info names the folders on this Mac
  cp "$plist" "$app/Contents/Info.plist"
  if [ "$name" = "OpenSkyDiver" ]; then
    /usr/libexec/PlistBuddy -c "Add :SourceCommit string $(git rev-parse HEAD)" "$app/Contents/Info.plist"
    version="${SKYDRIFT_RELEASE_VERSION:-$(git tag --points-at HEAD --sort=-version:refname |
      sed -nE 's/^v([0-9]+\.[0-9]+\.[0-9]+)$/\1/p' | head -n 1)}"
    if [ -n "$version" ]; then
      /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$app/Contents/Info.plist"
    fi
  fi
  printf 'APPL????' > "$app/Contents/PkgInfo"
  if [ -n "$icon" ]; then cp "$icon" "$app/Contents/Resources/AppIcon.icns"; fi
  if [ "$name" = OpenSkyDiver ]; then
    # The licenses of the code inside ask for their text to travel with every copy.
    cp -RX "$BIN/Skydrift_SkydriftClient.bundle" "$app/Contents/Resources/"
    cp ../src/skydrift/parakeet_worker.py "$app/Contents/Resources/parakeet_worker.py"
    mkdir "$app/Contents/Resources/Legal"
    cp -R ../LICENSE ../THIRD_PARTY_NOTICES.md ../licenses "$app/Contents/Resources/Legal/"
  fi
  if [ "$name" = OpenSkyDiver ] && [ "${SKYDRIFT_STANDALONE:-}" = 1 ]; then
    scripts/embed-python.sh "$app"
    # Everything inside is signed before the app around it.
    python="$app/Contents/Resources/python"
    find "$python" -type f \( -name '*.so' -o -name '*.dylib' \) | while IFS= read -r file; do sign_item "$file" 2>/dev/null; done
    for file in "$python"/bin/python3.*; do sign_item "$file" Resources/Python.entitlements; done
  fi
  sign_item "$app" "$ents"
  codesign --verify --strict --deep "$app"
  scripts/check-entitlements.sh "$app" "$ents"
  rm -rf "$OUT/$name.app"
  mv "$app" "$OUT/"
  app="$OUT/$name.app"
  echo "    built $app ($(codesign -dv "$app" 2>&1 | grep -E '^(Identifier|Signature|Authority)' | tr '\n' ' '))"
}

# File Provider adds FinderInfo to bundles on synced desktops, which breaks signing.
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$OUT"
make_app "OpenSkyDiver" SkydriftApp Resources/Skydrift-Info.plist Resources/Skydrift.entitlements Resources/AppIcon.icns
make_app "FixtureApp" FixtureApp Resources/FixtureApp-Info.plist Resources/FixtureApp.entitlements
# Headless client next to the apps, same signature.
cp "$BIN/skydrift-client" "$OUT/skydrift-client"
sign_item "$OUT/skydrift-client"

plutil -lint "$OUT/OpenSkyDiver.app/Contents/Info.plist" "$OUT/FixtureApp.app/Contents/Info.plist" >/dev/null
echo "==> done: $OUT/OpenSkyDiver.app $OUT/FixtureApp.app $OUT/skydrift-client"
if [ -z "$SIGN_ID" ] || [ "$SIGN_ID" = "-" ]; then
  echo "    ad-hoc signed; run 'make sign-cert' for a persistent local cert or set SKYDRIFT_SIGN_ID"
fi
