#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="IdleGuard"
VERSION="2.0.0"
BUILD_NUMBER="2"
BUILD_DIR="$ROOT_DIR/build"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"

INSTALL_APP=false
LAUNCH_APP=false
PACKAGE_DIST=false
RUN_TEST=false
UNIVERSAL=true

for arg in "$@"; do
    case "$arg" in
        --install) INSTALL_APP=true ;;
        --launch) LAUNCH_APP=true ;;
        --package) PACKAGE_DIST=true ;;
        --test) RUN_TEST=true ;;
        --native) UNIVERSAL=false ;;
        --universal) UNIVERSAL=true ;;
        *)
            echo "Unknown argument: $arg" >&2
            exit 1
            ;;
    esac
done

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS" "$RESOURCES"

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.idleguard</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

SDK_PATH="$(xcrun --show-sdk-path)"
SOURCES=(
    "$ROOT_DIR/Sources/Config.swift"
    "$ROOT_DIR/Sources/ProcessMonitor.swift"
    "$ROOT_DIR/Sources/AppDelegate.swift"
    "$ROOT_DIR/Sources/main.swift"
)

if $UNIVERSAL; then
    echo "==> Compiling ${APP_NAME} v${VERSION} (Universal arm64 + x86_64)..."
    swiftc -O \
        -target arm64-apple-macos13.0 \
        -sdk "$SDK_PATH" \
        -framework AppKit \
        -framework CoreGraphics \
        -framework Foundation \
        "${SOURCES[@]}" \
        -o "$BUILD_DIR/${APP_NAME}_arm64"
    swiftc -O \
        -target x86_64-apple-macos13.0 \
        -sdk "$SDK_PATH" \
        -framework AppKit \
        -framework CoreGraphics \
        -framework Foundation \
        "${SOURCES[@]}" \
        -o "$BUILD_DIR/${APP_NAME}_x86_64"
    lipo -create \
        "$BUILD_DIR/${APP_NAME}_arm64" \
        "$BUILD_DIR/${APP_NAME}_x86_64" \
        -output "$MACOS/$APP_NAME"
    rm -f "$BUILD_DIR/${APP_NAME}_arm64" "$BUILD_DIR/${APP_NAME}_x86_64"
    ARCH_TAG="universal"
else
    echo "==> Compiling ${APP_NAME} v${VERSION} (native $(uname -m))..."
    swiftc -O \
        -sdk "$SDK_PATH" \
        -framework AppKit \
        -framework CoreGraphics \
        -framework Foundation \
        "${SOURCES[@]}" \
        -o "$MACOS/$APP_NAME"
    ARCH_TAG="$(uname -m)"
fi

echo "==> Generating AppIcon.icns..."
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"

swift - "$ICONSET_DIR" <<'SWIFT'
import AppKit

let outDir = CommandLine.arguments[1]
let sizes: [(String, CGFloat)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (filename, size) in sizes {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(size),
        pixelsHigh: Int(size),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: size, height: size)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let bounds = NSRect(x: 0, y: 0, width: size, height: size)
    let inset = size * 0.08
    let cardRect = bounds.insetBy(dx: inset, dy: inset)
    let radius = size * 0.22
    let path = NSBezierPath(roundedRect: cardRect, xRadius: radius, yRadius: radius)

    let gradient = NSGradient(
        starting: NSColor(calibratedRed: 0.34, green: 0.34, blue: 0.84, alpha: 1.0),
        ending: NSColor(calibratedRed: 0.14, green: 0.13, blue: 0.32, alpha: 1.0)
    )!
    gradient.draw(in: path, angle: -65)

    NSColor(calibratedWhite: 1.0, alpha: 0.16).setStroke()
    path.lineWidth = max(1.0, size * 0.012)
    path.stroke()

    let symbolConfig = NSImage.SymbolConfiguration(pointSize: size * 0.44, weight: .semibold)
        .applying(NSImage.SymbolConfiguration(paletteColors: [NSColor(calibratedWhite: 0.98, alpha: 1.0)]))
    if let symbol = NSImage(systemSymbolName: "bolt.shield.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(symbolConfig)
    {
        let symSize = symbol.size
        let drawRect = NSRect(
            x: (size - symSize.width) / 2.0,
            y: (size - symSize.height) / 2.0,
            width: symSize.width,
            height: symSize.height
        )
        symbol.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
    }

    NSGraphicsContext.restoreGraphicsState()

    let pngData = rep.representation(using: .png, properties: [:])!
    try pngData.write(to: URL(fileURLWithPath: "\(outDir)/\(filename)"))
}
SWIFT

iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES/AppIcon.icns"
rm -rf "$ICONSET_DIR"

echo "==> Ad-hoc code signing $APP_BUNDLE..."
codesign --force --deep --sign - "$APP_BUNDLE"

cat > "$BUILD_DIR/idle-guard" <<'CLI'
#!/bin/zsh
CMD="${1:-toggle}"
case "$CMD" in
  on|off|toggle)
    swift -e "import Foundation; DistributedNotificationCenter.default().postNotificationName(Notification.Name(\"com.local.idleguard.command\"), object: \"$CMD\", userInfo: nil, deliverImmediately: true)"
    echo "IdleGuard command sent: $CMD"
    ;;
  *)
    echo "Usage: idle-guard [on|off|toggle]"
    exit 1
    ;;
esac
CLI
chmod +x "$BUILD_DIR/idle-guard"

echo "==> Built successfully: $APP_BUNDLE"
lipo -info "$MACOS/$APP_NAME"

if $RUN_TEST; then
    echo "==> Running IdleGuard v2 multi-scenario self-test..."
    "$MACOS/$APP_NAME" --self-test
fi

if $PACKAGE_DIST; then
    echo "==> Packaging release artifacts into $DIST_DIR..."
    rm -rf "$DIST_DIR"
    mkdir -p "$DIST_DIR"

    ZIP_NAME="${APP_NAME}-v${VERSION}-macOS-${ARCH_TAG}.zip"
    DMG_NAME="${APP_NAME}-v${VERSION}-macOS-${ARCH_TAG}.dmg"
    STAGE_DIR="$BUILD_DIR/dmg-stage"
    rm -rf "$STAGE_DIR"
    mkdir -p "$STAGE_DIR"
    ditto "$APP_BUNDLE" "$STAGE_DIR/$APP_NAME.app"
    cp "$BUILD_DIR/idle-guard" "$STAGE_DIR/idle-guard"
    chmod +x "$STAGE_DIR/idle-guard"
    ln -s /Applications "$STAGE_DIR/Applications"

    ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$DIST_DIR/$ZIP_NAME"
    hdiutil create \
        -volname "$APP_NAME v$VERSION" \
        -srcfolder "$STAGE_DIR" \
        -ov -format UDZO \
        "$DIST_DIR/$DMG_NAME" >/dev/null
    rm -rf "$STAGE_DIR"

    (cd "$DIST_DIR" && shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > SHA256SUMS.txt)
    echo "==> Packaged:"
    ls -lh "$DIST_DIR"
fi

if $INSTALL_APP; then
    echo "==> Installing to /Applications/${APP_NAME}.app..."
    pkill -x "$APP_NAME" 2>/dev/null || true
    rm -rf "/Applications/${APP_NAME}.app"
    ditto "$APP_BUNDLE" "/Applications/${APP_NAME}.app"
    codesign --force --deep --sign - "/Applications/${APP_NAME}.app"
    echo "==> Installed: /Applications/${APP_NAME}.app"
fi

if $LAUNCH_APP; then
    if $INSTALL_APP; then
        open "/Applications/${APP_NAME}.app"
    else
        open "$APP_BUNDLE"
    fi
    echo "==> Launched ${APP_NAME}."
fi
