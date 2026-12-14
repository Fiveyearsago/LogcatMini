#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
swift build -c release
APP_DIR="$PROJECT_DIR/dist/Logcat Mini.app"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp .build/release/LogcatMini "$APP_DIR/Contents/MacOS/LogcatMini"
cp .build/release/IOSSimulatorBridge "$APP_DIR/Contents/MacOS/IOSSimulatorBridge"
HELPER="$APP_DIR/Contents/Helpers/Logcat Mini 跳板机连接.app"
mkdir -p "$HELPER/Contents/MacOS"
cp .build/release/BastionConnector "$HELPER/Contents/MacOS/BastionConnector"
cp scripts/BastionConnector-Info.plist "$HELPER/Contents/Info.plist"
mkdir -p "$APP_DIR/Contents/Resources/Licenses"
cp docs/licenses/idb.txt "$APP_DIR/Contents/Resources/Licenses/idb.txt"
ditto .build/release/LogcatMini_LogcatMini.bundle "$APP_DIR/Contents/Resources/LogcatMini_LogcatMini.bundle"
cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.songran.LogcatMini</string>
<key>CFBundleName</key><string>Logcat Mini</string>
<key>CFBundleDisplayName</key><string>Logcat Mini</string>
<key>CFBundleExecutable</key><string>LogcatMini</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.23.0</string>
<key>CFBundleVersion</key><string>41</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
<key>NSHighResolutionCapable</key><true/>
<!-- The request replay tool explicitly supports user-entered HTTP as well as HTTPS endpoints.
     HTTPS certificate validation remains the URLSession system default. -->
<key>NSAppTransportSecurity</key><dict><key>NSAllowsArbitraryLoads</key><true/></dict>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>NSHumanReadableCopyright</key><string>Logcat Mini · Personal build</string>
</dict></plist>
PLIST
# Persist the version's creation time in the app, so launching or copying it
# never changes the date shown in About. Share packages inherit this metadata.
RELEASE_DATE="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
/usr/libexec/PlistBuddy -c "Add :LogcatMiniReleaseDate string $RELEASE_DATE" "$APP_DIR/Contents/Info.plist"
if [ ! -f "$PROJECT_DIR/dist/AppIcon.icns" ]; then
    swift scripts/make-icon.swift "$PROJECT_DIR/dist/AppIcon.iconset"
    iconutil -c icns "$PROJECT_DIR/dist/AppIcon.iconset" -o "$PROJECT_DIR/dist/AppIcon.icns"
fi
cp "$PROJECT_DIR/dist/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
bash scripts/sign-mac-app.sh "$APP_DIR"
printf 'Built: %s\n' "$APP_DIR"
if [ "${1:-}" = "--install" ]; then
    INSTALL_DIR="$HOME/Applications/Logcat Mini.app"
    if [[ ! -d "$INSTALL_DIR" && -d "/Applications/Logcat Mini.app" ]]; then
        INSTALL_DIR="/Applications/Logcat Mini.app"
    fi
    INSTALLED_HELPER="$INSTALL_DIR/Contents/Helpers/Logcat Mini 跳板机连接.app"
    if [[ -d "$INSTALLED_HELPER" ]] && codesign --verify '-R=anchor apple generic' "$INSTALLED_HELPER" 2>/dev/null; then
        REQUIREMENT=$(codesign --display -r- "$INSTALLED_HELPER" 2>&1 | sed -n 's/^designated => //p')
        if [[ -z "$REQUIREMENT" ]] || ! codesign --verify --all-architectures "-R=$REQUIREMENT" "$HELPER"; then
            echo "更新已停止：跳板机连接工具与已安装版本的签名身份不同。请检查 bastionSigningIdentity。" >&2
            exit 1
        fi
    fi
    INSTALL_PARENT=$(dirname "$INSTALL_DIR")
    mkdir -p "$INSTALL_PARENT"
    STAGING=$(mktemp -d "$INSTALL_PARENT/.LogcatMini-install.XXXXXX")
    trap 'rm -rf "$STAGING"' EXIT
    ditto "$APP_DIR" "$STAGING/Logcat Mini.app"
    if [[ -d "$INSTALL_DIR" ]]; then
        # Swap complete bundles, preserving the mapped executable of a running log session.
        /usr/bin/swift -e '
            import Darwin
            if renamex_np(CommandLine.arguments[1], CommandLine.arguments[2], UInt32(RENAME_SWAP)) != 0 {
                perror("Installing Logcat Mini")
                exit(1)
            }
        ' "$STAGING/Logcat Mini.app" "$INSTALL_DIR"
    else
        mv "$STAGING/Logcat Mini.app" "$INSTALL_DIR"
    fi
    printf 'Installed: %s\n' "$INSTALL_DIR"
fi
