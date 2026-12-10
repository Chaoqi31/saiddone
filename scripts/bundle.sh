#!/usr/bin/env bash
# Package dist/SaidDone.app.
#
#   scripts/bundle.sh            # release build
#   scripts/bundle.sh debug
#
# With Xcode and its Metal toolchain, the build goes through xcodebuild, which compiles MLX's shaders so on-device
# AI (Qwen) runs. With only the Command Line Tools it goes through SwiftPM: on-device speech and every cloud engine
# work, on-device AI does not. Set SAIDDONE_REQUIRE_METAL=1 to fail instead of shipping without Metal shaders.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
APP="dist/SaidDone.app"
VER="${SAIDDONE_VERSION:-2.2.0}"
VER="${VER#v}"
BASE_VER="${VER%%[-+]*}"
IFS=. read -r V_MAJ V_MIN V_PAT _ <<< "$BASE_VER"
V_MAJ="${V_MAJ:-0}"
V_MIN="${V_MIN:-0}"
V_PAT="${V_PAT:-0}"
BUILD="${SAIDDONE_BUILD:-$((10#$V_MAJ * 10000 + 10#$V_MIN * 100 + 10#$V_PAT))}"

if [[ "$(xcode-select -p)" != *CommandLineTools* ]] && xcrun --find metal >/dev/null 2>&1; then
  SCHEME_CONFIG=$([ "$CONFIG" = debug ] && echo Debug || echo Release)
  DERIVED="${SAIDDONE_DERIVED_DATA:-/tmp/dd-saiddone}"
  SOURCE_PACKAGES="${SAIDDONE_SOURCE_PACKAGES:-$DERIVED/SourcePackages}"
  PACKAGE_CACHE="${SAIDDONE_PACKAGE_CACHE:-$HOME/Library/Caches/org.swift.swiftpm}"
  echo "Building with xcodebuild ($SCHEME_CONFIG, MLX shaders included)…"
  xcodebuild -scheme SaidDone -configuration "$SCHEME_CONFIG" \
    -derivedDataPath "$DERIVED" \
    -clonedSourcePackagesDirPath "$SOURCE_PACKAGES" \
    -packageCachePath "$PACKAGE_CACHE" \
    -destination 'platform=macOS,arch=arm64' \
    -quiet build
  PRODUCTS="$DERIVED/Build/Products/$SCHEME_CONFIG"
else
  if [[ "${SAIDDONE_REQUIRE_METAL:-0}" == "1" ]]; then
    echo "error: SAIDDONE_REQUIRE_METAL=1 requires full Xcode and the Metal toolchain (run: xcodebuild -downloadComponent MetalToolchain)" >&2
    exit 1
  fi
  echo "Building with SwiftPM ($CONFIG). No Metal toolchain, so on-device AI is unavailable in this build."
  swift build -c "$CONFIG" --product SaidDone
  PRODUCTS="$(swift build -c "$CONFIG" --show-bin-path)"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$PRODUCTS/SaidDone" "$APP/Contents/MacOS/SaidDone"
if [[ "$CONFIG" != "debug" ]]; then
  strip -x "$APP/Contents/MacOS/SaidDone"
fi
# Resource bundles (MLX's metallib, tokenizer fallbacks). Xcode's generated accessors look in Contents/Resources.
for bundle in "$PRODUCTS"/*.bundle; do
  [ -e "$bundle" ] || continue
  cp -R "$bundle" "$APP/Contents/Resources/"
done

if [[ "${SAIDDONE_REQUIRE_METAL:-0}" == "1" ]]; then
  if [[ -z "$(find "$APP/Contents/Resources" \( -name 'default.metallib' -o -name 'mlx.metallib' \) -print -quit)" ]]; then
    echo "error: SAIDDONE_REQUIRE_METAL=1 set, but neither default.metallib nor mlx.metallib was found in $APP/Contents/Resources" >&2
    exit 1
  fi
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>             <string>SaidDone</string>
  <key>CFBundleDisplayName</key>      <string>SaidDone</string>
  <key>CFBundleIdentifier</key>       <string>com.saiddone.app</string>
  <key>CFBundleExecutable</key>       <string>SaidDone</string>
  <key>CFBundleIconFile</key>         <string>AppIcon</string>
  <key>CFBundlePackageType</key>      <string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VER}</string>
  <key>CFBundleVersion</key>          <string>${BUILD}</string>
  <key>LSMinimumSystemVersion</key>   <string>14.0</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key>
  <array><string>en</string><string>zh-Hans</string></array>
  <key>LSUIElement</key>              <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>SaidDone listens while you use its shortcut, and turns what you say into text.</string>
</dict>
</plist>
PLIST

./scripts/make-icon.sh "$APP/Contents/Resources/AppIcon.icns" >/dev/null
cp -R Resources/*.lproj "$APP/Contents/Resources/"

# A stable identity keeps the Accessibility grant across rebuilds; ad-hoc signing changes it every build.
IDENTITY="-"
if security find-identity -v -p codesigning 2>/dev/null | grep -q "SaidDone Dev"; then
  IDENTITY="SaidDone Dev"
fi

# Sign inside-out instead of deprecated --deep.
while IFS= read -r -d '' bin; do
  codesign --force --sign "$IDENTITY" "$bin"
done < <(find "$APP/Contents" -type f \( -name '*.dylib' -o -name '*.so' \) -print0)

while IFS= read -r item; do
  [[ -n "$item" ]] || continue
  if [[ "$item" == *.bundle && ! -f "$item/Info.plist" && ! -f "$item/Contents/Info.plist" ]]; then
    continue
  fi
  codesign --force --sign "$IDENTITY" "$item"
done < <(
  find "$APP/Contents" -mindepth 1 -maxdepth 4 -type d \
    \( -name '*.framework' -o -name '*.xpc' -o -name '*.appex' -o -name '*.app' -o -name '*.bundle' \) \
    | awk '{ print length($0) "\t" $0 }' | sort -rn | cut -f2-
)

codesign --force --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"
echo "Built $APP ($VER, build $BUILD)"
