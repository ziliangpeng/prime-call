import Foundation
import Testing

/// Checks the committed Resources/AppIcon.icns: it is a valid icns
/// container and covers every standard macOS icon pixel size.
@Test func appIconCoversAllStandardSizes() throws {
    let icnsURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // PrimeCallTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // repo root
        .appendingPathComponent("Resources/AppIcon.icns")

    let data = try Data(contentsOf: icnsURL)
    #expect(data.count > 8)
    #expect(String(decoding: data.prefix(4), as: UTF8.self) == "icns")

    // TLV entries: 4-byte type, 4-byte total length (including the header).
    // Pixel size per icon type; iconutil emits one entry per distinct size.
    // ic11–ic14 are the @2x variants: ic11 covers 32 px because it is
    // 16x16@2x (not a second 32x32 encoding), ic12 is 32x32@2x, ic13
    // 128x128@2x, ic14 256x256@2x, ic10 512x512@2x.
    let pixelSizesByType: [String: Int] = [
        "ic04": 16, "icp4": 16,    // 16x16
        "ic05": 32, "icp5": 32,    // 32x32
        "ic11": 32,                // 16x16@2x
        "ic12": 64,                // 32x32@2x
        "ic07": 128,               // 128x128
        "ic08": 256,               // 256x256
        "ic13": 256,               // 128x128@2x
        "ic09": 512,               // 512x512
        "ic14": 512,               // 256x256@2x
        "ic10": 1024,              // 512x512@2x
    ]

    var available = Set<Int>()
    var offset = 8
    var entryCount = 0
    while offset + 8 <= data.count {
        let type = String(decoding: data.subdata(in: offset..<offset + 4), as: UTF8.self)
        let length = data.subdata(in: offset + 4..<offset + 8).reduce(0) { ($0 << 8) | Int($1) }
        #expect(length >= 8, "icns entry \(type) has a valid length")
        if let size = pixelSizesByType[type] { available.insert(size) }
        offset += length
        entryCount += 1
    }
    #expect(offset == data.count, "icns entries exactly cover the file")
    #expect(entryCount >= 7, "icns has the standard entries")

    // 16, 32, 64, 128, 256, 512 (1x and 2x of 16/32/128/256/512).
    #expect(available.isSuperset(of: [16, 32, 64, 128, 256, 512, 1024]))
}
