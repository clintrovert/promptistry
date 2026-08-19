#!/usr/bin/env bash
# Build Promptistry.app + promptistry CLI from a plain SwiftPM checkout (no Xcode).
# Usage: Scripts/bundle.sh [--install]
#   --install  also copy Promptistry.app to /Applications and promptistry to ~/.local/bin
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "building (release)…"
swift build -c release

BIN="$ROOT/.build/release"
APP="$ROOT/dist/Promptistry.app"

rm -rf "$ROOT/dist"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Manifests"

cp "$BIN/PromptistryApp" "$APP/Contents/MacOS/Promptistry"
cp "$ROOT/Manifests/"*.json "$APP/Contents/Resources/Manifests/"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>Promptistry</string>
    <key>CFBundleIdentifier</key><string>com.promptistry.app</string>
    <key>CFBundleName</key><string>Promptistry</string>
    <key>CFBundleDisplayName</key><string>Promptistry</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# Ad-hoc signature: fine for local use; no App Store path from SwiftPM anyway.
codesign --force -s - "$APP/Contents/MacOS/Promptistry"
codesign --force -s - "$APP"

# CLI: ship as `promptistry` (built as promptistry-cli — APFS is case-insensitive,
# so the target couldn't be named `promptistry` next to `Promptistry`).
mkdir -p "$ROOT/dist/bin"
cp "$BIN/promptistry-cli" "$ROOT/dist/bin/promptistry"
mkdir -p "$ROOT/dist/bin/Manifests"
cp "$ROOT/Manifests/"*.json "$ROOT/dist/bin/Manifests/"
codesign --force -s - "$ROOT/dist/bin/promptistry"

echo "built:"
echo "  $APP"
echo "  $ROOT/dist/bin/promptistry"

if [[ "${1:-}" == "--install" ]]; then
    rm -rf /Applications/Promptistry.app
    cp -R "$APP" /Applications/
    mkdir -p "$HOME/.local/bin" "$HOME/.local/bin/Manifests"
    # rm first: overwriting a signed binary in place invalidates the kernel's
    # signature cache and the next exec dies with SIGKILL.
    rm -f "$HOME/.local/bin/promptistry"
    cp "$ROOT/dist/bin/promptistry" "$HOME/.local/bin/promptistry"
    cp "$ROOT/Manifests/"*.json "$HOME/.local/bin/Manifests/"
    echo "installed: /Applications/Promptistry.app and ~/.local/bin/promptistry"
fi
