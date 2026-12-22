#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_NAME="VOBSmith"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
BUNDLE_ID="com.vobsmith.app"
VERSION="${VOBSMITH_VERSION:-0.1.0}"
BUNDLE_DEPS="${BUNDLE_DEPS:-0}"

echo "==> Building $APP_NAME ($VERSION) in release mode..."
cd "$ROOT_DIR"
swift build -c release --disable-index-store

BIN_PATH="$(swift build -c release --show-bin-path)/$APP_NAME"
if [[ ! -x "$BIN_PATH" ]]; then
    echo "Error: Built executable not found at $BIN_PATH"
    exit 1
fi

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Frameworks"
mkdir -p "$APP_BUNDLE/Contents/Resources/bin"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

if [[ -f "$ROOT_DIR/Resources/AppIcon.icns" ]]; then
    cp "$ROOT_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
EOF

if [[ "$BUNDLE_DEPS" == "1" ]]; then
    echo "==> Bundling Homebrew dylibs (libmpv, libdvdread) & HandBrakeCLI..."
    if [[ -x "/opt/homebrew/bin/HandBrakeCLI" ]]; then
        cp -L "/opt/homebrew/bin/HandBrakeCLI" "$APP_BUNDLE/Contents/Resources/bin/HandBrakeCLI"
        chmod +x "$APP_BUNDLE/Contents/Resources/bin/HandBrakeCLI"
    fi

    if command -v dylibbundler >/dev/null 2>&1; then
        dylibbundler -of -cd -b \
            -x "$APP_BUNDLE/Contents/MacOS/$APP_NAME" \
            -d "$APP_BUNDLE/Contents/Frameworks" \
            -p "@executable_path/../Frameworks/"

        if [[ -x "$APP_BUNDLE/Contents/Resources/bin/HandBrakeCLI" ]]; then
            dylibbundler -of -cd -b \
                -x "$APP_BUNDLE/Contents/Resources/bin/HandBrakeCLI" \
                -d "$APP_BUNDLE/Contents/Frameworks" \
                -p "@executable_path/../../Frameworks/"
        fi
    else
        echo "Warning: dylibbundler not installed (brew install dylibbundler). Copying direct dylibs only."
        for lib in /opt/homebrew/lib/libmpv.2.dylib /opt/homebrew/lib/libdvdread.8.dylib; do
            if [[ -f "$lib" ]]; then
                cp -L "$lib" "$APP_BUNDLE/Contents/Frameworks/"
            fi
        done
    fi
fi

echo "==> Ad-hoc code signing $APP_BUNDLE..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "==> Done: $APP_BUNDLE"
