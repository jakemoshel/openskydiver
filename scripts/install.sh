#!/bin/sh
# From a fresh clone to a working OpenSkyDiver.app in one command.
#
#   scripts/install.sh            Python brain in .venv + OpenSkyDiver.app (release build)
#   scripts/install.sh --debug    faster debug build of the app
#   scripts/install.sh --brain    only the Python brain (no Swift build)
#   scripts/install.sh --open     open OpenSkyDiver.app when done
#
# Needs macOS 14+, the Command Line Tools (Swift 6) and Python 3.11+ (or uv,
# which fetches Python for you). Installs pinned dependencies only, into
# .venv inside this folder (an alias to a private venv for paths with a colon).
# Writes one small file that tells the app where
# its brain lives: ~/Library/Application Support/Skydrift/brain.json.
# The first app build also makes a signing certificate in your login keychain, so
# macOS keeps the app's permissions after a rebuild; it may ask for your password.
# Nothing is installed system-wide and no key is asked for here.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$ROOT"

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
  fi
fi

APP_BUILD=1
OPEN=0
for arg in "$@"; do
  case "$arg" in
    --debug) SKYDRIFT_CONFIG=debug; export SKYDRIFT_CONFIG ;;
    --brain) APP_BUILD=0 ;;
    --open) OPEN=1 ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg (see --help)"; exit 2 ;;
  esac
done

step() { printf '\n==> %s\n' "$1"; }
fail() { printf '\nerror: %s\n' "$1" >&2; exit 1; }
START=$(date +%s)

[ "$(uname -s)" = Darwin ] || fail "OpenSkyDiver runs on macOS only."
MACOS_MAJOR=$(sw_vers -productVersion | cut -d. -f1)
[ "$MACOS_MAJOR" -ge 14 ] || fail "OpenSkyDiver needs macOS 14 or newer (this Mac has $(sw_vers -productVersion))."

# ---------------------------------------------------------------- Python brain
step "Python brain (.venv)"
SUPPORT="$HOME/Library/Application Support/Skydrift"
ALIAS="$ROOT/.venv"
VENV="$ALIAS"
EXTERNAL_VENV=0
case "$ROOT" in
  *:*)
    # uv won't create a venv whose path contains the PATH separator. Use a
    # private location specific to this physical checkout, not a shared venv.
    EXTERNAL_VENV=1
    STORE="$SUPPORT/checkout-venvs"
    case "$STORE" in *:*) fail "The home directory also contains a colon. Clone into a path without colons and reinstall." ;; esac
    CHECKSUM=$(printf '%s' "$ROOT" | shasum -a 256)
    SLOT="$STORE/${CHECKSUM%% *}"
    VENV="$SLOT/venv"
    MARKER="$SLOT/.openskydrive-checkout-venv"
    if [ -e "$ALIAS" ] || [ -L "$ALIAS" ]; then
      if [ ! -L "$ALIAS" ] || [ "$(readlink "$ALIAS")" != "$VENV" ]; then
        fail "Leaving the existing $ALIAS untouched. Move it aside and run the installer again."
      fi
    fi
    [ ! -L "$STORE" ] || fail "Leaving the existing $STORE symlink untouched."
    (umask 077; mkdir -p "$STORE")
    if (umask 077; mkdir "$SLOT") 2>/dev/null; then
      (umask 077; : > "$MARKER")
    elif [ -L "$SLOT" ] || [ ! -f "$MARKER" ] || [ -L "$MARKER" ]; then
      fail "Leaving the existing $SLOT untouched; it is not an OpenSkyDiver checkout environment."
    fi
    [ ! -L "$VENV" ] || fail "Leaving the existing $VENV symlink untouched."
    ;;
esac
UV="$(command -v uv || true)"
pick_python() {
  for name in python3.13 python3.12 python3.11 python3; do
    p="$(command -v "$name" || true)"
    [ -n "$p" ] || continue
    if "$p" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' 2>/dev/null; then
      echo "$p"; return 0
    fi
  done
  return 1
}
if [ ! -x "$VENV/bin/python" ] || ! "$VENV/bin/python" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' 2>/dev/null; then
  if [ "$EXTERNAL_VENV" = 0 ]; then
    rm -rf "$VENV"
  elif [ -e "$VENV" ]; then
    fail "The managed venv at $VENV is incomplete or unusable. Move that venv aside and rerun the installer."
  fi
  if [ -n "$UV" ]; then
    "$UV" venv --quiet --python ">=3.11" "$VENV"
  else
    PY="$(pick_python)" || fail "Python 3.11 or newer is missing. Install uv (https://docs.astral.sh/uv/) or Python from python.org or Homebrew (brew install python)."
    "$PY" -m venv "$VENV"
  fi
fi
echo "    $("$VENV/bin/python" --version) at $VENV"
if [ -n "$UV" ]; then
  "$UV" pip install --quiet --python "$VENV/bin/python" -e "$ROOT"
else
  "$VENV/bin/python" -m pip install --quiet --disable-pip-version-check -e "$ROOT"
fi
"$VENV/bin/python" -m skydrift.cli --version >/dev/null || fail "the brain did not import; see the pip output above"
if [ "$EXTERNAL_VENV" = 1 ]; then
  # os.symlink never follows or overwrites a destination, including a directory
  # created after the check above. Installing again keeps the existing alias.
  "$VENV/bin/python" -c '
import os, sys
target, alias = sys.argv[1:]
try:
    os.symlink(target, alias)
except FileExistsError:
    if not os.path.islink(alias) or os.readlink(alias) != target:
        sys.exit(f"error: leaving the existing {alias} untouched")
' "$VENV" "$ALIAS"
fi
echo "    brain installed (pinned dependencies)"

# ---------------------------------------------------------------- Swift app
if [ "$APP_BUILD" = 1 ]; then
  step "OpenSkyDiver.app (Swift)"
  command -v swift >/dev/null 2>&1 || fail "Swift is missing. Install the Command Line Tools: xcode-select --install"
  SWIFT_VERSION=$(swift --version 2>/dev/null | sed -n 's/.*Swift version \([0-9]*\)\..*/\1/p' | head -1)
  [ "${SWIFT_VERSION:-0}" -ge 6 ] || fail "Swift 6 or newer is needed (found: $(swift --version 2>&1 | head -1)). Update the Command Line Tools."
  # macOS ties Accessibility, Screen Recording and Microphone to the signature.
  # One certificate, made once on this Mac, keeps them across rebuilds.
  if [ -z "${SKYDRIFT_SIGN_ID:-}" ] && [ -z "$(sh "$ROOT/app/scripts/installed-identity.sh")" ]; then
    "$ROOT/app/scripts/sign-cert.sh" || echo "    no signing certificate: macOS will ask for the permissions again after each rebuild (fix: make sign-cert)"
  fi
  "$ROOT/app/scripts/bundle.sh"
fi

# Tell the app where its brain is. Paths only, never keys.
SUPPORT="$HOME/Library/Application Support/Skydrift"
mkdir -p "$SUPPORT"
"$VENV/bin/python" -c 'import json, sys; json.dump({"python": sys.argv[1], "root": sys.argv[2]}, open(sys.argv[3], "w"), indent=2)' \
  "$VENV/bin/python" "$ROOT" "$SUPPORT/brain.json"
echo "    recorded in $SUPPORT/brain.json"

SPEECH_DIR="$SUPPORT/models/parakeet-mlx"
SPEECH_WORKER="$SPEECH_DIR/parakeet_worker.py"
if [ -f "$SUPPORT/models/parakeet-mlx.json" ] && [ -d "$SPEECH_DIR" ]; then
  if ! cmp -s "$ROOT/src/skydrift/parakeet_worker.py" "$SPEECH_WORKER" 2>/dev/null; then
    cp "$ROOT/src/skydrift/parakeet_worker.py" "$SPEECH_WORKER.tmp" && mv -f "$SPEECH_WORKER.tmp" "$SPEECH_WORKER"
    echo "    refreshed $SPEECH_WORKER"
  fi
fi

# ---------------------------------------------------------------- done
END=$(date +%s)
step "Ready in $((END - START)) s"
if [ "$APP_BUILD" = 1 ]; then
  echo "    open app/build/OpenSkyDiver.app  the app starts its brain by itself"
  echo "    Onboarding asks you to connect a cloud planner for general requests."
fi
echo "    make doctor                     check permissions and keys, with fixes in plain words"
echo "    make brain                      run the brain by hand (for the CLI or another client)"
if [ "$OPEN" = 1 ] && [ "$APP_BUILD" = 1 ]; then
  open "$ROOT/app/build/OpenSkyDiver.app"
fi
