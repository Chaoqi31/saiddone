#!/usr/bin/env bash
# Run the test suite. With only the Command Line Tools installed (no Xcode), Swift Testing's module is
# distributed in a shape SwiftPM cannot use directly: the framework-form load registers none of the
# testing macros, and the cross-import overlay `_Testing_Foundation` has no module of its own. We
# flatten the swiftmodule onto the import path, synthesize an empty overlay module, and link the
# framework by name. With full Xcode none of this is needed and the flags are skipped.
set -euo pipefail
cd "$(dirname "$0")/.."

FLAGS=()
if [[ "$(xcode-select -p)" == *CommandLineTools* ]]; then
  DEV="$(xcode-select -p)/Library/Developer"
  SUPPORT=".build/testing-support"
  mkdir -p "$SUPPORT"

  rm -rf "$SUPPORT/Testing.swiftmodule"
  cp -R "$DEV/Frameworks/Testing.framework/Versions/A/Modules/Testing.swiftmodule" "$SUPPORT/"

  OVERLAY="$SUPPORT/_Testing_Foundation.swiftmodule"
  if [[ ! -e "$OVERLAY" ]]; then
    printf '// empty\n' | swiftc -emit-module -module-name _Testing_Foundation \
      -sdk "$(xcrun --show-sdk-path)" -target arm64-apple-macos14.0 -o "$OVERLAY" -
  fi

  FLAGS=(
    -Xswiftc -I -Xswiftc "$PWD/$SUPPORT"
    -Xlinker -F -Xlinker "$DEV/Frameworks"
    -Xlinker -framework -Xlinker Testing
    -Xlinker -rpath -Xlinker "$DEV/Frameworks"
    -Xlinker -rpath -Xlinker "$(xcode-select -p)/usr/lib"
  )
fi

if (( ${#FLAGS[@]} )); then
  swift test "${FLAGS[@]}" "$@"
else
  swift test "$@"
fi
