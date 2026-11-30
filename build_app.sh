#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

SKIP_BUILD=false
STAGE_ONLY=false
for arg in "$@"; do
    case "$arg" in
        --skip-build)
            SKIP_BUILD=true
            ;;
        --stage-only)
            STAGE_ONLY=true
            ;;
    esac
done

echo "🔨 Crims Office v4 (macOS Native SwiftUI) derleniyor..."
if [ "$SKIP_BUILD" = false ]; then
    swift build -c release
fi

if [ ! -x ".build/release/ClawOffice" ]; then
    echo "❌ Derlenmiş ikili bulunamadı: .build/release/ClawOffice" >&2
    exit 1
fi

APP_DIR="build/Crims Office.app"
rm -rf "$APP_DIR" "build/ClawOffice.app"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp ".build/release/ClawOffice" "$APP_DIR/Contents/MacOS/CrimsOffice"

if [ -d ".build/release/ClawOffice_ClawOffice.bundle" ]; then
    cp -R ".build/release/ClawOffice_ClawOffice.bundle" "$APP_DIR/Contents/Resources/"
fi
cp -R "Sources/ClawOffice/Resources/avatars" "$APP_DIR/Contents/Resources/avatars"
if [ -d "Sources/ClawOffice/Resources/artifacts" ]; then
    cp -R "Sources/ClawOffice/Resources/artifacts" "$APP_DIR/Contents/Resources/artifacts"
fi
if [ -f "swarms-runtime/swarms_bridge.py" ]; then
    mkdir -p "$APP_DIR/Contents/Resources/swarms-runtime"
    cp "swarms-runtime/swarms_bridge.py" "$APP_DIR/Contents/Resources/swarms-runtime/"
fi
mkdir -p "$APP_DIR/Contents/Resources/Data"
for data_asset in "Data/pricing_table.json" "Data/retrieval_bridge.py"; do
    if [ -f "$data_asset" ]; then
        cp "$data_asset" "$APP_DIR/Contents/Resources/Data/"
    fi
done

if [ -d "Assets/AppIcon.iconset" ] && command -v iconutil >/dev/null 2>&1; then
    echo "🎨 macOS AppIcon.icns (Crims Office) oluşturuluyor..."
    iconutil -c icns "Assets/AppIcon.iconset" -o "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

cat > "$APP_DIR/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>CrimsOffice</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIdentifier</key><string>com.crimsoffice.macos.v4</string>
    <key>CFBundleName</key><string>Crims Office</string>
    <key>CFBundleDisplayName</key><string>Crims Office</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>4.0.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Crims Office yerel Swarms ve OpenClaw geçit servisleriyle (127.0.0.1) haberleşmek için yerel ağ izni kullanır.</string>
    <key>NSRemovableVolumesUsageDescription</key>
    <string>Crims Office harici diskteki proje dosyalarını ve çalışma alanını yönetmek için çıkarılabilir disk erişimine ihtiyaç duyar.</string>
    <key>NSDocumentsFolderUsageDescription</key>
    <string>Crims Office belgeler klasöründeki proje ve şablon dosyalarını yönetmek için erişim gerektirir.</string>
    <key>NSDesktopFolderUsageDescription</key>
    <string>Crims Office masaüstündeki proje dosyalarını yönetmek için erişim gerektirir.</string>
    <key>NSDownloadsFolderUsageDescription</key>
    <string>Crims Office indirilenler klasöründeki proje dosyalarını yönetmek için erişim gerektirir.</string>
</dict>
</plist>
EOF

mkdir -p "$HOME/.openclaw/workspace/skills"
for skill_dir in Templates/workspace/skills/*; do
    [ -d "$skill_dir" ] || continue
    slug="$(basename "$skill_dir")"
    mkdir -p "$HOME/.openclaw/workspace/skills/$slug"
    cp -f "$skill_dir/SKILL.md" "$HOME/.openclaw/workspace/skills/$slug/SKILL.md"
done

# Kalıcı TCC izni için geçerli Apple Development kimliği ile imzala
xattr -dr com.apple.quarantine "$APP_DIR" 2>/dev/null || true
DEV_IDENTITY=$(security find-identity -p codesigning -v | grep "Apple Development" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)

if [ -n "$DEV_IDENTITY" ]; then
    echo "🔏 Kod imzalama: $DEV_IDENTITY ile kalıcı imzalanıyor..."
    codesign --force --deep --sign "$DEV_IDENTITY" "$APP_DIR"
else
    echo "🔏 Kod imzalama: Sabit kural (designated requirement) ile imzalanıyor..."
    codesign --force --deep -s - -r='designated => identifier "com.crimsoffice.macos.v4"' "$APP_DIR"
fi

if [ "$STAGE_ONLY" = true ]; then
    echo "✅ Hazır (Stage-Only): $APP_DIR"
    exit 0
fi

# Parola/AppleEvents TCC istemeden temiz sonlandır ve uygun kullanıcı dizinine kur
INSTALL_DIR="/Applications/Crims Office.app"
USER_INSTALL_DIR="$HOME/Applications/Crims Office.app"
LEGACY_APP="/Applications/ClawOffice.app"
pkill -TERM -x "CrimsOffice" 2>/dev/null || true
pkill -TERM -x "ClawOffice" 2>/dev/null || true
pkill -TERM -f "swarms_bridge.py" 2>/dev/null || true
pkill -TERM -f "retrieval_bridge.py" 2>/dev/null || true
for _ in $(seq 1 20); do
    if ! pgrep -x "CrimsOffice" >/dev/null 2>&1 && ! pgrep -x "ClawOffice" >/dev/null 2>&1; then
        break
    fi
    sleep 0.15
done
pkill -KILL -x "CrimsOffice" 2>/dev/null || true
pkill -KILL -x "ClawOffice" 2>/dev/null || true

TARGET_INSTALL="$INSTALL_DIR"
if [ -d "$LEGACY_APP" ]; then
    rm -rf "$LEGACY_APP" 2>/dev/null || true
fi

if rm -rf "$INSTALL_DIR" 2>/dev/null && ditto "$APP_DIR" "$INSTALL_DIR" 2>/dev/null; then
    echo "📦 /Applications dizinine kopyalandı: $INSTALL_DIR"
else
    echo "📦 /Applications yazılamadı (izin/parola gerektirmeyen kullanıcı klasörüne kuruluyor): $USER_INSTALL_DIR"
    mkdir -p "$HOME/Applications"
    rm -rf "$USER_INSTALL_DIR"
    ditto "$APP_DIR" "$USER_INSTALL_DIR"
    TARGET_INSTALL="$USER_INSTALL_DIR"
fi

xattr -dr com.apple.quarantine "$TARGET_INSTALL" 2>/dev/null || true
if [ -n "$DEV_IDENTITY" ]; then
    codesign --force --deep --sign "$DEV_IDENTITY" "$TARGET_INSTALL"
else
    codesign --force --deep -s - -r='designated => identifier "com.crimsoffice.macos.v4"' "$TARGET_INSTALL"
fi

# Refresh macOS LaunchServices icon cache for the new Crims Office bundle
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$TARGET_INSTALL" >/dev/null 2>&1 || true

echo "✅ Hazır: $TARGET_INSTALL"
open "$TARGET_INSTALL"
