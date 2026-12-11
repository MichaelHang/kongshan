import AVFoundation
import Foundation

/// 读取音频文件内嵌的歌词文本。
///
/// 优先级：AVFoundation 元数据（MP3 的 USLT、M4A 的 ©lyr）→ 容器直解。
/// 容器直解是必需的：AVFoundation 在 macOS 上不暴露 FLAC 的 Vorbis comment，
/// APE 更是完全不认；而空山的曲库恰好以这两种无损格式为主。
///
/// 所有读取都只碰文件头尾的元数据区，不把整首歌读进内存。
public enum EmbeddedLyricsReader {
    public static func read(at url: URL) async -> String? {
        if let text = await readViaAVFoundation(url), !text.isEmpty { return text }
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "flac", "fla":
            return readFLAC(at: url)
        case "ape", "mpc", "wv":
            // APEv2 tag 也常被写进 MusePack / WavPack，格式相同。
            return readAPEv2(at: url)
        default:
            return readAPEv2(at: url) ?? readFLAC(at: url)
        }
    }

    // MARK: - AVFoundation

    private static func readViaAVFoundation(_ url: URL) async -> String? {
        let asset = AVURLAsset(url: url)
        let items = (try? await asset.load(.metadata)) ?? []
        let wanted: Set<String> = [
            AVMetadataIdentifier.iTunesMetadataLyrics.rawValue,
            AVMetadataIdentifier.id3MetadataUnsynchronizedLyric.rawValue,
        ]
        for item in items where wanted.contains(item.identifier?.rawValue ?? "") {
            if let text = try? await item.load(.stringValue) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    // MARK: - 通用小工具

    private static func readBytes(at url: URL, offset: UInt64, length: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: offset)
            return try handle.read(upToCount: length)
        } catch {
            return nil
        }
    }

    /// 内嵌歌词的编码没有保证：UTF-8 最常见，中文老文件常是 GB18030。
    private static func decode(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        ))
        return String(data: data, encoding: gb18030)
    }

    private static func le32(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let b0 = UInt32(data[offset])
        let b1 = UInt32(data[offset + 1]) << 8
        let b2 = UInt32(data[offset + 2]) << 16
        let b3 = UInt32(data[offset + 3]) << 24
        return b0 | b1 | b2 | b3
    }

    // MARK: - FLAC / Vorbis comment

    private static func readFLAC(at url: URL) -> String? {
        guard let magic = readBytes(at: url, offset: 0, length: 4),
              magic == Data("fLaC".utf8) else { return nil }

        var offset: UInt64 = 4
        // FLAC 的 metadata block 都在文件头；超过 1MB 还没找到就放弃。
        for _ in 0..<64 {
            guard let header = readBytes(at: url, offset: offset, length: 4), header.count == 4 else { break }
            let type = header[0] & 0x7F
            let isLast = (header[0] & 0x80) != 0
            let length = Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
            offset += 4

            if type == 4 { // Vorbis comment
                guard let block = readBytes(at: url, offset: offset, length: min(length, 1_000_000)),
                      let lyrics = parseVorbisComment(block) else { return nil }
                return lyrics
            }
            if isLast { break }
            offset += UInt64(length)
            if offset > 1_048_576 { break }
        }
        return nil
    }

    private static func parseVorbisComment(_ data: Data) -> String? {
        var pos = 0
        guard let vendorLength = le32(data, at: pos) else { return nil }
        pos += 4 + Int(vendorLength)
        guard let count = le32(data, at: pos) else { return nil }
        pos += 4

        for _ in 0..<min(Int(count), 512) {
            guard let length = le32(data, at: pos) else { break }
            pos += 4
            let size = Int(length)
            guard size <= 1_000_000, pos + size <= data.count else { break }
            let entryData = data[pos..<(pos + size)]
            pos += size
            guard let entry = decode(Data(entryData)),
                  let equals = entry.firstIndex(of: "=") else { continue }
            let key = String(entry[..<equals]).uppercased()
            guard key == "LYRICS" || key == "UNSYNCEDLYRICS" || key == "LYRIC" else { continue }
            let value = String(entry[entry.index(after: equals)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { return value }
        }
        return nil
    }

    // MARK: - APEv2 tag

    private static func readAPEv2(at url: URL) -> String? {
        // APEv2 footer 在文件尾 32 字节处；部分文件后面还跟一个 128 字节的
        // ID3v1，此时要往回 160。比这更小的文件直接放弃——UInt64 减法下溢
        // 会 trap。tagSize 字段损坏时同理，所以上界收紧到 footer 之前的
        // 实际字节数，而不是只跟整个文件比。
        guard let fileSizeNumber = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber else { return nil }
        let fileSize = fileSizeNumber.uint64Value

        for back in [UInt64(32), UInt64(160)] {
            guard fileSize >= back else { continue }
            let footerOffset = fileSize - back
            guard let footer = readBytes(at: url, offset: footerOffset, length: 32), footer.count == 32,
                  footer[0..<8] == Data("APETAGEX".utf8),
                  let tagSize = le32(footer, at: 12),
                  let itemCount = le32(footer, at: 16),
                  tagSize > 32, UInt64(tagSize) <= footerOffset + 32 else { continue }

            let tagStart = footerOffset + 32 - UInt64(tagSize)
            guard let tag = readBytes(at: url, offset: tagStart, length: Int(tagSize)),
                  tag.count == Int(tagSize) else { continue }
            if let lyrics = parseAPEItems(tag, count: Int(itemCount)) { return lyrics }
        }
        return nil
    }

    private static func parseAPEItems(_ data: Data, count: Int) -> String? {
        var pos = 0
        for _ in 0..<min(count, 1024) {
            guard let size = le32(data, at: pos), pos + 8 <= data.count else { break }
            pos += 4 // flags
            let keyStart = pos
            while pos < data.count, data[pos] != 0 { pos += 1 }
            guard pos < data.count else { break }
            let key = String(decoding: data[keyStart..<pos], as: UTF8.self).lowercased()
            pos += 1 // key 的终止 0

            let valueEnd = min(pos + Int(size), data.count)
            let valueData = data[pos..<valueEnd]
            pos = valueEnd

            guard key == "lyrics" || key == "unsyncedlyrics" else { continue }
            let text = decode(Data(valueData))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !text.isEmpty { return text }
        }
        return nil
    }
}
