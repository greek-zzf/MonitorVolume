#!/bin/bash
# 编译软件并打包成 DMG。只能在 Mac 上运行：
#
#   bash build.sh
#
# 如果钥匙串里有 Apple 的“Developer ID Application”证书，会自动用它签名。
# 要一并公证，先运行一次下面的命令保存凭据，再设置 NOTARY_PROFILE：
#
#   xcrun notarytool store-credentials monitor-volume
#   NOTARY_PROFILE=monitor-volume bash build.sh

set -euo pipefail
cd "$(dirname "$0")"
source ./config.sh

say()  { printf '%s\n' "$*"; }
fail() { printf '\n[失败] %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || fail "只能在 Mac 上编译。"
if ! xcode-select -p >/dev/null 2>&1; then
    xcode-select --install >/dev/null 2>&1 || true
    fail "请先在弹窗里安装“命令行开发者工具”，装完再运行一次。"
fi

rm -rf build dist
mkdir -p build dist
APP="build/${APP_NAME}.app"

say "1/4 测试核心逻辑"
xcrun clang -std=gnu11 -Wall -o build/core_test Tests/core_test.c -framework CoreAudio
./build/core_test

say "2/4 编译"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources"
# 软件只支持 Apple 芯片。ARCHS 只在自动编译时用来在 Intel 机器上生成界面截图
xcrun clang -arch "${ARCHS:-arm64}" -mmacosx-version-min=14.2 -std=gnu11 -O2 -fobjc-arc -Wall \
    -framework Cocoa -framework ApplicationServices -framework CoreAudio \
    -framework IOKit -framework QuartzCore -framework ServiceManagement \
    -o "${APP}/Contents/MacOS/${APP_NAME}" Sources/main.m
sed -e "s/@APP_NAME@/${APP_NAME}/g" -e "s/@BUNDLE_ID@/${BUNDLE_ID}/g" -e "s/@VERSION@/${VERSION}/g" \
    Resources/Info.plist.in > "${APP}/Contents/Info.plist"
plutil -lint -s "${APP}/Contents/Info.plist"
cp Resources/AppIcon.icns Resources/Credits.html THIRD_PARTY_NOTICES.txt "${APP}/Contents/Resources/"

say "3/4 签名"
IDENTITY="${SIGN_IDENTITY:-}"
if [ -z "${IDENTITY}" ]; then
    IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
        | sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | head -1 || true)"
fi
if [ -n "${IDENTITY}" ]; then
    codesign --force --options runtime --timestamp --entitlements Resources/App.entitlements \
        --sign "${IDENTITY}" "${APP}"
    say "    已用 ${IDENTITY} 签名"
else
    codesign --force --entitlements Resources/App.entitlements --sign - "${APP}"
    say "    没有找到 Developer ID 证书，使用临时签名"
fi
codesign --verify --strict "${APP}"

say "4/4 打包"
STAGE="build/stage"
DMG="dist/${APP_NAME}-${VERSION}.dmg"
mkdir -p "${STAGE}"
cp -R "${APP}" "${STAGE}/"
ln -s /Applications "${STAGE}/应用程序"
cp "Resources/首次打开说明.txt" "${STAGE}/"
hdiutil create -quiet -volname "${APP_NAME}" -srcfolder "${STAGE}" -ov -format UDZO "${DMG}"

if [ -n "${IDENTITY}" ] && [ -n "${NOTARY_PROFILE:-}" ]; then
    say "    正在提交苹果公证，通常要几分钟"
    codesign --force --timestamp --sign "${IDENTITY}" "${DMG}"
    xcrun notarytool submit "${DMG}" --keychain-profile "${NOTARY_PROFILE}" --wait
    xcrun stapler staple "${DMG}"
    say "[完成] ${DMG} 已公证，别人下载后可以直接打开。"
else
    say "[完成] ${DMG}"
    say "这个版本没有公证，别人第一次打开时要到“系统设置 → 隐私与安全性”点“仍要打开”。"
fi
