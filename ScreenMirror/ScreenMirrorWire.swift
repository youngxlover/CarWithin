import Foundation

/// Length-prefixed framing between the ReplayKit upload extension and the main app.
///
/// TCP is a byte stream, so one encoded access unit cannot be identified by receive
/// boundaries. Every frame uses this wire format:
///
/// - 4 bytes big-endian body length
/// - 1 byte codec (1 = H.264, 2 = H.265)
/// - 1 byte flags (bit 0 = random-access picture)
/// - 2 bytes big-endian picture width
/// - 2 bytes big-endian picture height
/// - Annex-B access unit, including SPS/PPS on keyframes
enum ScreenMirrorWire {
    static let port: UInt16 = 17654
    static let headerLength = 10
    static let maximumBodyLength = 8 * 1024 * 1024 + 6

    struct Frame {
        let codec: UInt8
        let keyframe: Bool
        let width: Int
        let height: Int
        let accessUnit: Data
    }

    /// Display settings sent from the main app to the upload extension over the loopback link.
    /// They mirror CarWithin's own display controls (codec, resolution, frame rate, orientation).
    struct Settings: Equatable {
        var codec: UInt8 = 1          // 1 = H.264, 2 = H.265
        var width: UInt16 = 0         // 0 = follow the native screen size
        var height: UInt16 = 0
        var fps: UInt16 = 30
        var rotation: UInt8 = 0       // 0 = auto (follow device), 1 = force landscape, 2 = force portrait
        var bitrate: UInt32 = 6_000_000

        var commandLine: String {
            "CONFIG codec=\(codec);w=\(width);h=\(height);fps=\(fps);rot=\(rotation);bps=\(bitrate)\n"
        }

        static func parse(line: String) -> Settings? {
            guard line.hasPrefix("CONFIG ") else { return nil }
            var value = Settings()
            for field in line.dropFirst("CONFIG ".count).split(separator: ";") {
                let parts = field.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let key = String(parts[0]), raw = String(parts[1])
                switch key {
                case "codec": guard let n = UInt8(raw), n == 1 || n == 2 else { return nil }; value.codec = n
                case "w": guard let n = UInt16(raw) else { return nil }; value.width = n
                case "h": guard let n = UInt16(raw) else { return nil }; value.height = n
                case "fps": guard let n = UInt16(raw), (1...120).contains(n) else { return nil }; value.fps = n
                case "rot": guard let n = UInt8(raw), n <= 2 else { return nil }; value.rotation = n
                case "bps": guard let n = UInt32(raw), (100_000...40_000_000).contains(n) else { return nil }; value.bitrate = n
                default: break
                }
            }
            return value
        }
    }

    static func makeFrame(accessUnit: Data, codec: UInt8, keyframe: Bool, width: Int, height: Int) -> Data? {
        let length = 6 + accessUnit.count
        guard length <= maximumBodyLength,
              (1...65_535).contains(width), (1...65_535).contains(height) else { return nil }
        var packet = Data(capacity: 4 + length)
        appendBE32(UInt32(length), to: &packet)
        packet.append(codec)
        packet.append(keyframe ? 1 : 0)
        appendBE16(UInt16(width), to: &packet)
        appendBE16(UInt16(height), to: &packet)
        packet.append(accessUnit)
        return packet
    }

    /// Consumes all complete frames from `buffer`, leaving any partial tail in place.
    static func parseFrames(from buffer: inout Data) -> [Frame] {
        var frames: [Frame] = []
        var offset = buffer.startIndex
        let end = buffer.endIndex
        func be16(_ at: Int) -> Int {
            Int(buffer[at]) << 8 | Int(buffer[at + 1])
        }
        func be32(_ at: Int) -> Int {
            Int(buffer[at]) << 24 | Int(buffer[at + 1]) << 16 | Int(buffer[at + 2]) << 8 | Int(buffer[at + 3])
        }
        while end - offset >= 4 {
            let length = be32(offset)
            guard length >= 6, length <= maximumBodyLength else {
                // Resynchronize at the next length prefix instead of growing a corrupt buffer.
                buffer.removeAll(keepingCapacity: true)
                return []
            }
            let packetEnd = offset + 4 + length
            guard packetEnd <= end else { break }
            let codec = buffer[offset + 4]
            let flags = buffer[offset + 5]
            let width = be16(offset + 6)
            let height = be16(offset + 8)
            let accessUnit = Data(buffer[(offset + 10)..<packetEnd])
            frames.append(Frame(codec: codec, keyframe: flags & 1 != 0,
                                width: width, height: height, accessUnit: accessUnit))
            offset = packetEnd
        }
        if offset > buffer.startIndex { buffer.removeSubrange(buffer.startIndex..<offset) }
        return frames
    }

    private static func appendBE16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    private static func appendBE32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value >> 24))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }
}
