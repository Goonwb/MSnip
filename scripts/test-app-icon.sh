#!/usr/bin/env bash
# 以同一份标志比较系统实际选择的图标，不启动或安装应用。
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/msnip-icon.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
bash scripts/build-app-icon.sh "$work" "$work/resources" 14.0
cd "$work"
test -s resources/Assets.car
# 未知文件布局和缺失分层资源都必须被拒绝。
mkdir -p invalid/compiled
cp before.json invalid/
printf 'unsupported' > invalid/compiled/Assets.car
echo '[{"Platform":"macosx"}]' > invalid/after.json
if ./compact invalid 2>/dev/null || ./compact invalid --verify 2>/dev/null; then
    echo "异常图标目录未被拦截" >&2
    exit 1
fi
test "$(stat -f %z resources/AppIcon.icns)" -le 49152
iconutil -c iconset resources/AppIcon.icns -o legacy.iconset

# 旧系统应与单独的 icns 一致，新系统应与未裁剪的分层目录一致。
echo 'print("icon fixture")' > main.swift
swiftc main.swift -o Fixture
for kind in Legacy Full Compact; do
    dir="$kind.app/Contents"
    mkdir -p "$dir/MacOS" "$dir/Resources"
    cp Fixture "$dir/MacOS/"
    cp resources/AppIcon.icns "$dir/Resources/"
    plist="$dir/Info.plist"
    plutil -create xml1 "$plist"
    plutil -insert CFBundleIdentifier -string "org.example.MSnip.$kind.$(uuidgen)" "$plist"
    plutil -insert CFBundlePackageType -string APPL "$plist"
    plutil -insert CFBundleExecutable -string Fixture "$plist"
    plutil -insert CFBundleIconFile -string AppIcon "$plist"
    if [ "$kind" != Legacy ]; then
        plutil -insert CFBundleIconName -string AppIcon "$plist"
        if [ "$kind" = Full ]; then
            cp compiled/Assets.car "$dir/Resources/"
        else
            cp resources/Assets.car "$dir/Resources/"
        fi
    fi
    codesign --force --sign - "$kind.app"
    codesign --verify --strict "$kind.app"
done

swift - <<'SWIFT'
import AppKit

func bitmap(_ path: String) throws -> NSBitmapImageRep {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    guard let image = NSBitmapImageRep(data: data) else { fatalError(path) }
    return image
}

let files = try FileManager.default.contentsOfDirectory(atPath: "legacy.iconset")
let images = try files.filter { $0.hasSuffix(".png") }.map { try bitmap("legacy.iconset/" + $0) }
precondition(Set(images.map(\.pixelsWide)).isSuperset(of: [32, 64, 128, 256, 512, 1024]))
for image in images {
    let size = image.pixelsWide
    precondition(size == image.pixelsHigh)
    let opaque = (0..<size).filter { image.colorAt(x: $0, y: size / 2)!.alphaComponent > 0.5 }
    precondition(abs(Double(opaque.count) - Double(size) * 0.804) < 2, "底板尺寸异常")
    precondition(opaque.first! + opaque.last! == size - 1, "底板未居中")
    precondition(image.colorAt(x: size / 2, y: Int(Double(size) * 0.92))!.alphaComponent < 0.15,
                 "底部阴影过重")
}

let layer = try bitmap("AppIcon.icon/Assets/Crop.png")
precondition(layer.pixelsWide == 1024 && layer.pixelsHigh == 1024)
precondition(layer.colorAt(x: 512, y: 512)!.alphaComponent == 0, "前景不应包含底板")
precondition(layer.colorAt(x: 322, y: 215)!.alphaComponent == 1, "前景重复留白")
precondition(layer.colorAt(x: 580, y: 430)!.blueComponent > 0.8, "缺少蓝色方块")

let dark = try bitmap("AppIcon.icon/Assets/CropDark.png")
precondition(dark.pixelsWide == 1024 && dark.pixelsHigh == 1024)
precondition(dark.colorAt(x: 512, y: 512)!.alphaComponent == 0)
precondition(layer.colorAt(x: 322, y: 300)!.redComponent < 0.2 &&
             dark.colorAt(x: 322, y: 300)!.redComponent > 0.85, "深浅外观未区分裁切线")
let blue = dark.colorAt(x: 580, y: 430)!
precondition(blue.blueComponent > 0.9 && blue.redComponent < 0.5, "深色蓝色方块异常")

func systemIcon(_ kind: String) throws -> Data {
    let path = URL(fileURLWithPath: kind + ".app").standardizedFileURL.path
    let icon = NSWorkspace.shared.icon(forFile: path)
    icon.size = NSSize(width: 256, height: 256)
    let bitmap = NSBitmapImageRep(data: icon.tiffRepresentation!)!
    return bitmap.representation(using: .png, properties: [:])!
}
let legacy = try systemIcon("Legacy")
let full = try systemIcon("Full")
let compact = try systemIcon("Compact")
precondition(full != legacy, "对照图标未区分，无法判断系统是否选用原生分层")
if #available(macOS 26, *) {
    precondition(compact == full, "分层图标与原始目录显示不一致")
} else {
    precondition(compact == legacy, "旧版图标回退不一致")
}
print("通过系统图标对照检查", ProcessInfo.processInfo.operatingSystemVersionString)
SWIFT
