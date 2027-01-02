#!/bin/zsh
# Builds "build/AI照片备份.app" with Swift Package Manager (needs Xcode).
# Usage: scripts/build-app.sh [--install]   (--install copies the app to /Applications)
set -euo pipefail

ROOT="${0:A:h:h}"
cd "$ROOT"
APP="build/AI照片备份.app"

echo "▸ Compiling (release)…"
swift build -c release --product PhonePhotoBackup
BIN="$(swift build -c release --show-bin-path)/PhonePhotoBackup"

echo "▸ Assembling bundle…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/PhonePhotoBackup"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp -R Resources/*.lproj "$APP/Contents/Resources/"

echo "▸ Rendering icon…"
rm -rf build/AppIcon.iconset
swift scripts/make-icon.swift build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

echo "▸ Signing (ad-hoc)…"
# 用钥匙串里固定的开发证书签名：隐私权限按签名记，ad-hoc 每次重新编译 cdhash 都变、权限就丢；没有证书才退回 ad-hoc
SIGN_ID="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development: /{print $2; exit}')}"
xattr -cr "$APP"
if [ -x "$HOME/.claude/snippets/app-identity.sh" ]; then "$HOME/.claude/snippets/app-identity.sh" "$APP"; fi   # 作者、后台进程名
codesign --force --sign "${SIGN_ID:--}" --timestamp=none "$APP"
codesign --verify --strict "$APP"

if [[ "${1:-}" == "--install" ]]; then
  DEST="/Applications/AI照片备份.app"; BAK="$HOME/Applications/AI照片备份.app.bak-$(date +%F)"
  if [ -d "$DEST" ]; then   # keep one old copy to roll back to
    mkdir -p "$HOME/Applications"
    if [ -d "$BAK" ]; then trash "$DEST"; else mv "$DEST" "$BAK"; fi
  fi
  ditto "$APP" "$DEST"
  # Register again, otherwise `open -b <bundle id>` (how the MCP starts the app in the background) may not find it.
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST"
  echo "✔ Installed to /Applications/AI照片备份.app"
  # 装完顺手打好安装包，不等人说「打包新版」
  VER="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
  ZIP="$ROOT/build/AI照片备份-$VER.zip"
  rm -f "$ZIP" && ditto -c -k --keepParent "$APP" "$ZIP" && echo "✔ 安装包 $ZIP"
else
  echo "✔ Built $ROOT/$APP"
fi
