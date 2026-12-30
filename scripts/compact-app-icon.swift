// 仅处理 actool 单独编译 AppIcon.icon 的产物，不处理应用的通用资源目录。
// actool 会为旧系统烘焙整套位图。旧系统已有 AppIcon.icns，保留分层资源即可。
// BOM/CAR 布局不是公开 API。遇到未知结构就拒绝写入，清理后还必须用 assetutil
// 重建索引、校验文件并核对所有保留资源的属性、图层引用和内容摘要。
import Foundation

let root = URL(fileURLWithPath: CommandLine.arguments[1])
func require(_ ok: Bool, _ message: String) {
    if !ok {
        fputs("AppIcon: \(message)\n", stderr)
        exit(1)
    }
}

typealias Asset = [String: Any]
func inventory(_ name: String) throws -> [Asset] {
    let data = try Data(contentsOf: root.appendingPathComponent(name))
    guard let items = try JSONSerialization.jsonObject(with: data) as? [Asset],
          items.first?["Platform"] as? String == "macosx" else {
        throw CocoaError(.fileReadCorruptFile)
    }
    return Array(items.dropFirst())
}

let before = try inventory("before.json")
let fallback = ["Icon Image", "MultiSized Image", "PackedImage"]
let layers = before.filter { !fallback.contains($0["AssetType"] as? String ?? "") }
let stacks = layers.filter { $0["AssetType"] as? String == "IconImageStack" }
let appearances = Set(stacks.compactMap { $0["Appearance"] as? String })
require(appearances.isSuperset(of: ["NSAppearanceNameAqua", "NSAppearanceNameDarkAqua", "ISAppearanceTintable"])
        && stacks.allSatisfy { $0["Name"] as? String == "AppIcon" && $0["LayerCount"] as? Int == 2 },
        "缺少完整的默认、深色或着色图层")
// 图层数相同也可能把深色前景误接成默认黑线，需逐个核对外观引用。
for (appearance, image) in [("NSAppearanceNameAqua", "Crop"),
                            ("NSAppearanceNameDarkAqua", "CropDark"),
                            ("ISAppearanceTintable", "CropDark")] {
    let path = "AppIcon_Assets/" + image
    let group = layers.first { $0["AssetType"] as? String == "IconGroup" &&
        $0["Name"] as? String == "AppIcon/MSnip" && $0["Appearance"] as? String == appearance }
    let children = group?["Layers"] as? [Asset]
    require(children?.first?["Name"] as? String == path &&
            layers.contains { $0["Name"] as? String == path && $0["PixelWidth"] as? Int == 1024 },
            "裁切标志缺失或前景引用错误：" + appearance)
}
if CommandLine.arguments.last == "--verify" {
    let after = try inventory("after.json")
    require((layers as NSArray).isEqual(to: after), "分层图标与 actool 编译结果不一致")
    exit(0)
}

// BOMStorage 使用大端块表。保持块编号，移除冗余切片及其键，重排其余块的位置。
let input = try Data(contentsOf: root.appendingPathComponent("compiled/Assets.car"))
func bytes(_ start: Int, _ length: Int) -> Data {
    require(start >= 0 && length >= 0 && start + length <= input.count, "块范围异常")
    return input.subdata(in: start..<(start + length))
}
func read(_ offset: Int, _ length: Int = 4) -> Int {
    bytes(offset, length).reduce(0) { $0 * 256 + Int($1) }
}
extension Data {
    mutating func put(_ value: Int, at offset: Int, width: Int = 4) {
        for i in 0..<width { self[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * (width - 1 - i))) }
    }
    mutating func align(_ unit: Int) { append(Data(count: (unit - count % unit) % unit)) }
}

require(bytes(0, 8) == Data("BOMStore".utf8) && read(8) == 1, "未知 BOM 格式")
let table = read(16)
var index = bytes(table, read(20))
let count = read(12)
require(count > 0 && count < 512 && count < read(table) && index.count >= 12 + count * 8, "未知块表")
func block(_ id: Int) -> Int {
    require((1...count).contains(id), "块编号越界")
    return read(table + 4 + id * 8)
}
func length(_ id: Int) -> Int { read(table + 8 + id * 8) }

// 单图标目录只需一页。叶子先存 (值块, 键块) 编号，随后内联一份有序键。
let header = block(1), tree = block(2)
require(bytes(header, 4) == Data("RATC".utf8) && bytes(tree, 4) == Data("tree".utf8), "未知 CAR 布局")
let leafID = read(tree + 8), page = block(leafID)
let rows = read(page + 2, 2), keySize = read(tree + 21)
let keys = page + 16 + rows * 8
require(read(page, 2) == 1 && read(page + 4) == 0 && read(page + 8) == 0 &&
        rows == before.count && rows == read(tree + 16) && rows < 256 &&
        keySize > 0 && length(leafID) == read(tree + 12) + rows * keySize &&
        keys + rows * keySize <= page + length(leafID), "不支持的资源树")
var removed = Set<Int>()
var pairs = Data(), inlineKeys = Data()
for row in 0..<rows {
    let pair = page + 12 + row * 8
    let valueID = read(pair), keyID = read(pair + 4)
    let value = block(valueID), key = bytes(block(keyID), length(keyID))
    require(key == bytes(keys + row * keySize, keySize) && length(valueID) >= 168 &&
            bytes(value, 4) == Data("ISTC".utf8), "切片或内联键异常")
    let name = String(decoding: bytes(value + 40, 128).prefix { $0 != 0 }, as: UTF8.self)
    if name == "AppIcon" || name.hasPrefix("ZZZZPackedAsset-") ||
        (name.hasPrefix("AppIcon") && name.hasSuffix(".png")) {
        removed.formUnion([valueID, keyID])
    } else {
        pairs.append(bytes(pair, 8))
        inlineKeys.append(key)
    }
}
let kept = layers.count
require(pairs.count == kept * 8 && removed.count == (rows - kept) * 2, "回退切片数量不符")
var output = bytes(0, 512)
for id in 1...count {
    let entry = 4 + 8 * id
    if removed.contains(id) {
        index.put(0, at: entry)
        index.put(0, at: entry + 4)
        continue
    }
    var data = bytes(block(id), length(id))
    if id == 1 {
        require(data.count >= 20 && data[16] == rows && read(header + 17, 3) == 0, "资源数不符")
        data[16] = UInt8(kept) // CARHEADER 计数为小端，已限制为单字节范围。
    } else if id == 2 {
        data.put(kept, at: 16)
    } else if id == leafID {
        data = data.prefix(12)
        data.put(kept, at: 2, width: 2)
        data.append(pairs)
        data.append(Data(count: 4))
        data.append(inlineKeys)
        data.count = read(tree + 12) + inlineKeys.count
    }
    output.align(16)
    index.put(output.count, at: entry)
    index.put(data.count, at: entry + 4)
    output.append(data)
}
output.align(16)
output.put(output.count, at: 24)
output.append(bytes(read(24), read(28)))
output.align(512)
output.put(output.count, at: 16)
output.append(index)
try output.write(to: root.appendingPathComponent("layers.car"))
