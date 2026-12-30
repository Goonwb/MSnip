#!/usr/bin/env bash
# 只编译图标。完整应用和图标回归都从仓库根目录调用，使用独立的空工作目录。
set -euo pipefail
work="$1"
resources="$2"
mkdir -p "$work/compiled" "$resources"
swiftc -O scripts/generate-icon.swift -o "$work/generate"
"$work/generate" "$resources/AppIcon.icns"
legacy=$(stat -f %z "$resources/AppIcon.icns")
echo "  AppIcon.icns: $legacy bytes"

# 只有 Command Line Tools 时仍可构建。Sequoia 自带的 assetutil 不能读 IconImageStack，
# 因此使用完整 Xcode 附带的新版工具，编译目标始终是 macOS。
sdk=$(xcrun --sdk macosx --show-sdk-version)
if [ "${sdk%%.*}" -lt 26 ] || ! xcrun --find actool >/dev/null 2>&1; then
    echo "  未找到完整 Xcode 的图标工具，仅使用 AppIcon.icns" >&2
    exit 0
fi
if [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 26 ]; then
    util=$(xcrun --find assetutil)
else
    util=$(xcrun --sdk iphoneos --find assetutil)
fi
"$work/generate" "$work/AppIcon.icon"
xcrun actool "$work/AppIcon.icon" --compile "$work/compiled" --platform macosx \
    --minimum-deployment-target "$3" --target-device mac --app-icon AppIcon \
    --optimization space --output-partial-info-plist "$work/info.plist"
test "$(plutil -extract CFBundleIconName raw "$work/info.plist")" = AppIcon
"$util" --info "$work/compiled/Assets.car" > "$work/before.json"
swiftc scripts/compact-app-icon.swift -o "$work/compact"
"$work/compact" "$work"
"$util" --update-bitmap "$work/layers.car" --output "$work/Assets.car"
"$util" --validate-file "$work/Assets.car"
"$util" --info "$work/Assets.car" > "$work/after.json"
"$work/compact" "$work" --verify
total=$((legacy + $(stat -f %z "$work/Assets.car")))
echo "  AppIcon.icns + Assets.car: $total bytes"
if [ "$total" -gt 100000 ]; then
    echo "图标总大小超过 100000 字节" >&2
    exit 1
fi
mv "$work/Assets.car" "$resources/Assets.car"
