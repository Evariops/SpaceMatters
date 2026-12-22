#!/bin/bash
# Prove that a bundle built by bundle.sh launches *as signed*.
# Usage: Packaging/smoke-test.sh [SpaceMatters.app]
#
# A signature can be valid and still make an app that dies at launch: the
# hardened runtime refuses any library it cannot vouch for, and only dyld says
# so (SPEC-12 §6.1). Nothing short of starting the process catches that.
set -euo pipefail
cd "$(dirname "$0")/.."

APP="${1:-SpaceMatters.app}"
MAIN="$APP/Contents/MacOS/SpaceMatters"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"

fail() { echo "error: $*" >&2; exit 1; }

codesign --verify --strict --verbose=2 "$APP"

for TARGET in "$APP" "$SPARKLE/Autoupdate" "$SPARKLE/Updater.app"; do
    DETAILS="$(codesign --display --verbose=2 "$TARGET" 2>&1)"
    case "$DETAILS" in
        *"flags="*"runtime"*) echo "✓ hardened runtime: $TARGET" ;;
        *) fail "no hardened runtime on $TARGET" ;;
    esac
done

# The app links Sparkle, so dyld must load the framework before the first line
# of ours runs: a headless scan that completes proves both.
"$MAIN" --scan Packaging >/dev/null || fail "the app does not run as signed (exit $?)"
echo "✓ the app starts, Sparkle included"

# The update helpers refuse to work without arguments. That is a normal exit;
# being killed by dyld or the kernel is not, and would strand every user on the
# version they have.
for HELPER in "$SPARKLE/Autoupdate" "$SPARKLE/Updater.app/Contents/MacOS/Updater"; do
    STATUS=0
    perl -e 'alarm 15; exec @ARGV' "$HELPER" >/dev/null 2>&1 || STATUS=$?
    case "$STATUS" in
        132 | 133 | 134 | 137 | 138 | 139) fail "$HELPER was killed at launch (exit $STATUS)" ;;
    esac
    echo "✓ helper starts: $HELPER"
done
