import Foundation

/// Uncompressed ("stored") zip archive with every file's data aligned to 64 bytes, as USDZ requires.
struct ZipWriter {
    private(set) var data = Data()
    private var central = Data()
    private var count: UInt16 = 0

    mutating func add(name: String, contents: Data) {
        let nameBytes = Data(name.utf8)
        let crc = CRC32.checksum(contents)
        let offset = UInt32(data.count)
        // Pad the extra field so the file data starts on a 64 byte boundary.
        let headerSize = 30 + nameBytes.count
        var padding = (64 - (data.count + headerSize + 4) % 64) % 64
        let extraLength = padding + 4
        padding = extraLength - 4

        var header = Data()
        header.appendLE(UInt32(0x04034b50))
        header.appendLE(UInt16(20))      // version needed
        header.appendLE(UInt16(0))       // flags
        header.appendLE(UInt16(0))       // stored
        header.appendLE(UInt16(0))       // time
        header.appendLE(UInt16(0x21))    // date: 1980-01-01
        header.appendLE(crc)
        header.appendLE(UInt32(contents.count))
        header.appendLE(UInt32(contents.count))
        header.appendLE(UInt16(nameBytes.count))
        header.appendLE(UInt16(extraLength))
        header.append(nameBytes)
        header.appendLE(UInt16(0x1986))  // private padding field id
        header.appendLE(UInt16(padding))
        header.append(Data(count: padding))
        data.append(header)
        data.append(contents)

        central.appendLE(UInt32(0x02014b50))
        central.appendLE(UInt16(20))
        central.appendLE(UInt16(20))
        central.appendLE(UInt16(0))
        central.appendLE(UInt16(0))
        central.appendLE(UInt16(0))
        central.appendLE(UInt16(0x21))
        central.appendLE(crc)
        central.appendLE(UInt32(contents.count))
        central.appendLE(UInt32(contents.count))
        central.appendLE(UInt16(nameBytes.count))
        central.appendLE(UInt16(0))      // extra
        central.appendLE(UInt16(0))      // comment
        central.appendLE(UInt16(0))      // disk
        central.appendLE(UInt16(0))      // internal attributes
        central.appendLE(UInt32(0))      // external attributes
        central.appendLE(offset)
        central.append(nameBytes)
        count += 1
    }

    func finished() -> Data {
        var out = data
        let centralOffset = UInt32(out.count)
        out.append(central)
        out.appendLE(UInt32(0x06054b50))
        out.appendLE(UInt16(0))
        out.appendLE(UInt16(0))
        out.appendLE(count)
        out.appendLE(count)
        out.appendLE(UInt32(central.count))
        out.appendLE(centralOffset)
        out.appendLE(UInt16(0))
        return out
    }
}

/// Reads the files of a stored (uncompressed) zip, such as a USDZ.
enum ZipReader {
    static func entries(_ archive: Data) -> [String: Data] {
        var result: [String: Data] = [:]
        let bytes = [UInt8](archive)
        var offset = 0
        func u16(_ o: Int) -> Int { Int(bytes[o]) | Int(bytes[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        while offset + 30 <= bytes.count, u32(offset) == 0x04034b50 {
            let method = u16(offset + 8)
            let compressed = u32(offset + 18)
            let nameLength = u16(offset + 26)
            let extraLength = u16(offset + 28)
            let nameStart = offset + 30
            guard nameStart + nameLength <= bytes.count else { break }
            let name = String(decoding: bytes[nameStart..<nameStart + nameLength], as: UTF8.self)
            let start = nameStart + nameLength + extraLength
            guard start + compressed <= bytes.count else { break }
            if method == 0 { result[name] = Data(bytes[start..<start + compressed]) }
            offset = start + compressed
        }
        return result
    }
}

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        data.withUnsafeBytes { raw in
            for byte in raw.bindMemory(to: UInt8.self) {
                crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFFFFFF
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: Float) { appendLE(value.bitPattern) }
}
