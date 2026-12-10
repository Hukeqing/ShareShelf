import AVFoundation
import CoreFoundation
import Foundation
import ImageIO

struct MusicCue: Equatable {
    let start: Double
    let end: Double?
    let text: String
}

enum MusicLyrics {
    case timed([MusicCue])
    case plain(String)

    func cue(at time: Double) -> Int? {
        guard case .timed(let cues) = self else { return nil }
        var low = 0
        var high = cues.count
        while low < high {
            let middle = (low + high) / 2
            if cues[middle].start <= time { low = middle + 1 }
            else { high = middle }
        }
        guard low > 0, cues[low - 1].end.map({ time < $0 }) ?? true else { return nil }
        return low - 1
    }

    static let sidecarExtensions = ["lrc", "srt", "vtt"]
    static let maxTextBytes = 512 * 1_024

    static func sidecar(_ data: Data, extension kind: String) -> MusicLyrics? {
        guard data.count <= maxTextBytes,
              let decoded = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else { return nil }
        switch kind {
        case "lrc": return lyrics(decoded)
        case "srt", "vtt": return timedSubtitles(decoded)
        default: return nil
        }
    }

    static func lyrics(_ raw: String) -> MusicLyrics? {
        guard raw.utf8.count <= maxTextBytes, let text = clean(raw) else { return nil }
        var cues: [MusicCue] = []
        var offset: Double = 0
        var remaining: [String] = []
        for line in lines(text) {
            var line = line[...]
            var starts: [Double] = []
            while line.first == "[", let close = line.firstIndex(of: "]") {
                let value = line[line.index(after: line.startIndex)..<close]
                line = line[line.index(after: close)...]
                if let start = timestamp(value), starts.count < 64 { starts.append(start) }
                if value.lowercased().hasPrefix("offset:"),
                   let millis = Int(value.dropFirst(7).trimmingCharacters(in: .whitespaces)) {
                    offset = Double(millis) / 1_000
                }
            }
            if let entry = clean(String(line)) {
                if starts.isEmpty { remaining.append(entry) }
                else if cues.count < 10_000 {
                    cues.append(contentsOf: starts.map { MusicCue(start: $0, end: nil, text: entry) })
                }
            }
        }
        if !cues.isEmpty {
            return .timed(cues.map { .init(start: max(0, $0.start + offset), end: nil, text: $0.text) }
                .sorted { $0.start < $1.start })
        }
        return clean(remaining.joined(separator: "\n")).map(MusicLyrics.plain)
    }

    private static func timedSubtitles(_ text: String) -> MusicLyrics? {
        var cues: [MusicCue] = []
        for block in normalized(text).components(separatedBy: "\n\n") {
            let rows = block.components(separatedBy: "\n")
            guard let timing = rows.firstIndex(where: { $0.contains("-->") }) else { continue }
            let edges = rows[timing].components(separatedBy: "-->")
            guard edges.count == 2,
                  let start = timestamp(edges[0].trimmingCharacters(in: .whitespaces)[...]),
                  let endText = edges[1].split(whereSeparator: \.isWhitespace).first,
                  let end = timestamp(endText), end > start,
                  let text = clean(rows.dropFirst(timing + 1).joined(separator: "\n")) else { continue }
            cues.append(.init(start: start, end: end, text: text))
            if cues.count == 10_000 { break }
        }
        return cues.isEmpty ? nil : .timed(cues.sorted { $0.start < $1.start })
    }

    private static func timestamp(_ value: Substring) -> Double? {
        let parts = value.replacingOccurrences(of: ",", with: ".").split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), let seconds = Double(parts[parts.count - 1]),
              let minutes = Int(parts[parts.count - 2]), seconds.isFinite, (0..<60).contains(seconds),
              (0...100_000).contains(minutes) else { return nil }
        let hours = parts.count == 3 ? (Int(parts[0]) ?? -1) : 0
        guard (0...100_000).contains(hours) else { return nil }
        return Double(hours * 3_600 + minutes * 60) + seconds
    }

    private static func lines(_ value: String) -> [String] { normalized(value).components(separatedBy: "\n") }
    private static func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    static func clean(_ text: String) -> String? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}\0")))
        return cleaned.isEmpty ? nil : cleaned
    }
}

struct MusicTags {
    var title: String?
    var artist: String?
    var album: String?
    var albumArtist: String?
    var genre: String?
    var date: String?
    var track: String?
    var disc: String?
    var composer: String?
    var artwork: CGImage?
    var lyrics: MusicLyrics?

    @MainActor static func load(from asset: AVAsset, supplemental: MusicTags, fileName: String) async -> MusicTags {
        var result = supplemental
        let common = (try? await asset.load(.commonMetadata)) ?? []
        let all = (try? await asset.load(.metadata)) ?? []
        func value(_ identifiers: [AVMetadataIdentifier]) async -> String? {
            for id in identifiers {
                for entry in common + all where entry.identifier == id {
                    if let string = try? await entry.load(.stringValue), let text = MusicLyrics.clean(string) {
                        return String(text.prefix(300))
                    }
                    if let number = try? await entry.load(.numberValue) { return number.stringValue }
                    if id == .iTunesMetadataTrackNumber || id == .iTunesMetadataDiscNumber,
                       let data = try? await entry.load(.dataValue), (6...8).contains(data.count) {
                        let bytes = Array(data)
                        let index = Int(bytes[2]) * 256 + Int(bytes[3])
                        if index > 0 { return String(index) }
                    }
                }
            }
            return nil
        }
        let rawTitle = await value([.commonIdentifierTitle, .iTunesMetadataSongName, .id3MetadataTitleDescription])
        let decoder = LegacyMusicText(fileName: fileName, rawTitle: rawTitle)
        if result.title == nil { result.title = decoder.repair(rawTitle) }
        if result.artist == nil { result.artist = decoder.repair(await value([.commonIdentifierArtist, .iTunesMetadataArtist, .id3MetadataLeadPerformer])) }
        if result.album == nil { result.album = decoder.repair(await value([.commonIdentifierAlbumName, .iTunesMetadataAlbum, .id3MetadataAlbumTitle])) }
        if result.albumArtist == nil { result.albumArtist = decoder.repair(await value([.iTunesMetadataAlbumArtist, .id3MetadataBand])) }
        if result.genre == nil { result.genre = decoder.repair(await value([.iTunesMetadataUserGenre, .id3MetadataContentType])) }
        if result.date == nil { result.date = await value([.iTunesMetadataReleaseDate, .id3MetadataYear, .commonIdentifierCreationDate]) }
        if result.track == nil { result.track = await value([.iTunesMetadataTrackNumber, .id3MetadataTrackNumber]) }
        if result.disc == nil { result.disc = await value([.iTunesMetadataDiscNumber, .id3MetadataPartOfASet]) }
        if result.composer == nil { result.composer = decoder.repair(await value([.commonIdentifierCreator, .iTunesMetadataComposer, .id3MetadataComposer])) }
        if result.artwork == nil {
            for item in common + all where [.commonIdentifierArtwork, .iTunesMetadataCoverArt, .id3MetadataAttachedPicture].contains(item.identifier) {
                if let bytes = try? await item.load(.dataValue), let image = thumbnail(bytes) {
                    result.artwork = image
                    break
                }
            }
        }
        if result.lyrics == nil {
            let direct = try? await asset.load(.lyrics)
            if let direct { result.lyrics = MusicLyrics.lyrics(direct) }
            if result.lyrics == nil {
                for item in all where [.iTunesMetadataLyrics, .id3MetadataUnsynchronizedLyric].contains(item.identifier) {
                    if let text = try? await item.load(.stringValue), let lyric = MusicLyrics.lyrics(text) {
                        result.lyrics = lyric
                        break
                    }
                }
            }
        }
        return result
    }

    static func thumbnail(_ data: Data) -> CGImage? {
        guard data.count <= 8 * 1_024 * 1_024, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 768
        ] as CFDictionary)
    }
}

private struct LegacyMusicText {
    private static let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
    ))
    private static let encodings: [String.Encoding] = [.utf8, .japaneseEUC, .shiftJIS, gb18030]
    private let fileStem: String
    private let useLegacy: Bool
    private let preferred: String.Encoding?

    init(fileName: String, rawTitle: String?) {
        let stem = (fileName as NSString).deletingPathExtension
        let hasEastAsianName = stem.unicodeScalars.contains { Self.isKana($0.value) || Self.isKanji($0.value) }
        let candidate = rawTitle.flatMap { Self.bestDecoding(of: $0, matching: stem, preferred: nil,
                                                              requiresKana: !hasEastAsianName) }
        fileStem = stem
        useLegacy = hasEastAsianName || candidate != nil
        preferred = candidate?.encoding
    }

    func repair(_ text: String?) -> String? {
        guard useLegacy, let text else { return text }
        if let decoded = Self.bestDecoding(of: text, matching: fileStem, preferred: preferred, requiresKana: false) {
            return decoded.text
        }
        if text.filter({ $0 == "¥" }).count > 1 || text.unicodeScalars.contains(where: { (0x80...0x9F).contains($0.value) }) {
            return nil
        }
        return text
    }

    private static func bestDecoding(
        of text: String, matching fileStem: String, preferred: String.Encoding?, requiresKana: Bool
    ) -> (text: String, encoding: String.Encoding)? {
        guard !text.unicodeScalars.contains(where: { isKana($0.value) || isKanji($0.value) }) else { return nil }
        let sourceBytes = [String.Encoding.isoLatin1, .windowsCP1252].compactMap { text.data(using: $0) }
        var best: (text: String, encoding: String.Encoding, score: Int)?
        for bytes in sourceBytes where bytes.filter({ $0 >= 0x80 }).count >= 2 {
            for encoding in encodings {
                guard let value = String(data: bytes, encoding: encoding), value != text,
                      !value.unicodeScalars.contains(where: { $0.value == 0xFFFD || (0x80...0x9F).contains($0.value) }) else { continue }
                let kana = value.unicodeScalars.filter { isKana($0.value) }.count
                let kanji = value.unicodeScalars.filter { isKanji($0.value) }.count
                guard kana + kanji > 0, !requiresKana || kana >= 2 else { continue }
                var score = kana * 4 + kanji * 2
                if !fileStem.isEmpty, fileStem.localizedCaseInsensitiveContains(value) { score += 10_000 }
                if encoding == preferred { score += 1_000 }
                if score > (best?.score ?? 0) { best = (value, encoding, score) }
            }
        }
        return best.map { ($0.text, $0.encoding) }
    }

    private static func isKana(_ scalar: UInt32) -> Bool { (0x3041...0x30FF).contains(scalar) }
    private static func isKanji(_ scalar: UInt32) -> Bool { (0x3400...0x9FFF).contains(scalar) }
}

enum FLACTags {
    static func read(using read: (Range<Int64>) async throws -> Data) async -> MusicTags {
        var result = MusicTags()
        guard let header = try? await read(0..<4), header == Data("fLaC".utf8) else { return result }
        var offset: Int64 = 4
        var frontCover = false
        for _ in 0..<64 {
            guard !Task.isCancelled, let block = try? await read(offset..<(offset + 4)), block.count == 4 else { break }
            let bytes = Array(block)
            let type = bytes[0] & 0x7F
            let size = Int64(bytes[1]) * 65_536 + Int64(bytes[2]) * 256 + Int64(bytes[3])
            offset += 4
            let range = offset..<(offset + size)
            offset += size
            if type == 4, size <= 1_024 * 1_024, let data = try? await read(range) {
                applyComments(data, to: &result)
            } else if type == 6, !frontCover, size <= 8 * 1_024 * 1_024,
                      let data = try? await read(range), let picture = picture(data),
                      (picture.front || result.artwork == nil) {
                result.artwork = picture.image
                frontCover = picture.front
            }
            if bytes[0] & 0x80 != 0 { break }
        }
        return result
    }

    private static func applyComments(_ data: Data, to tags: inout MusicTags) {
        var reader = Reader(data: data)
        guard reader.blob(littleEndian: true) != nil, let count = reader.uint32(littleEndian: true), count <= 5_000 else { return }
        var values: [String: String] = [:]
        for _ in 0..<count {
            guard let blob = reader.blob(littleEndian: true) else { break }
            guard let text = String(data: blob, encoding: .utf8), let equals = text.firstIndex(of: "="),
                  let value = MusicLyrics.clean(String(text[text.index(after: equals)...])) else { continue }
            let key = String(text[..<equals]).uppercased()
            if values[key] == nil { values[key] = value }
        }
        func tag(_ key: String) -> String? { values[key].map { String($0.prefix(300)) } }
        tags.title = tag("TITLE")
        tags.artist = tag("ARTIST")
        tags.album = tag("ALBUM")
        tags.albumArtist = tag("ALBUMARTIST")
        tags.genre = tag("GENRE")
        tags.date = tag("DATE")
        tags.track = tag("TRACKNUMBER")
        tags.disc = tag("DISCNUMBER")
        tags.composer = tag("COMPOSER")
        if let text = values["LYRICS"] ?? values["UNSYNCEDLYRICS"] { tags.lyrics = MusicLyrics.lyrics(text) }
    }

    private static func picture(_ data: Data) -> (front: Bool, image: CGImage)? {
        var reader = Reader(data: data)
        guard let type = reader.uint32(),
              let mime = reader.blob(), mime != Data("-->".utf8),
              reader.blob() != nil, reader.take(16) != nil,
              let imageData = reader.blob(), let image = MusicTags.thumbnail(imageData) else { return nil }
        return (type == 3, image)
    }

    private struct Reader {
        let data: Data
        var offset = 0

        mutating func take(_ length: Int) -> Data? {
            guard length >= 0, length <= data.count - offset else { return nil }
            let start = offset
            offset += length
            return data.subdata(in: start..<offset)
        }

        mutating func uint32(littleEndian: Bool = false) -> Int? {
            guard let data = take(4) else { return nil }
            let bytes = littleEndian ? Array(data.reversed()) : Array(data)
            return bytes.reduce(0) { ($0 << 8) | Int($1) }
        }

        mutating func blob(littleEndian: Bool = false) -> Data? {
            guard let length = uint32(littleEndian: littleEndian) else { return nil }
            return take(length)
        }
    }
}

enum ID3Lyrics {
    private static let encodings: [String.Encoding] = [.isoLatin1, .utf16, .utf16BigEndian, .utf8]

    static func read(using read: (Range<Int64>) async throws -> Data) async -> MusicLyrics? {
        guard let header = try? await read(0..<10), header.count == 10 else { return nil }
        let bytes = Array(header)
        let version = bytes[3]
        guard bytes.prefix(3).elementsEqual([73, 68, 51]), version == 3 || version == 4,
              bytes[5] & 0xC0 == 0, let length = syncSafe(bytes[6..<10]),
              length > 0, length <= 1_024 * 1_024,
              let frames = try? await read(10..<Int64(10 + length)), frames.count == length else { return nil }
        let data = Array(frames)
        var cursor = 0
        var plain: MusicLyrics?
        while data.count - cursor >= 10 {
            let id = String(decoding: data[cursor..<(cursor + 4)], as: UTF8.self)
            let lengthBytes = data[(cursor + 4)..<(cursor + 8)]
            let frameLength = version == 4 ? syncSafe(lengthBytes) : integer(lengthBytes)
            let flags = data[cursor + 9]
            cursor += 10
            guard let frameLength, frameLength > 0, frameLength <= data.count - cursor else { break }
            let payload = data[cursor..<(cursor + frameLength)]
            cursor += frameLength
            guard flags == 0, id == "SYLT" || id == "USLT",
                  let encoding = payload.first, Int(encoding) < encodings.count else { continue }
            if id == "SYLT", let timed = synchronized(Array(payload), encoding: encoding) { return timed }
            if id == "USLT", plain == nil {
                let payload = Array(payload)
                var cursor = 4
                if terminatedText(payload, from: &cursor, encoding: encoding) != nil, cursor <= payload.count {
                    plain = decode(payload[cursor...], encoding: encoding).flatMap(MusicLyrics.lyrics)
                }
            }
        }
        return plain
    }

    private static func synchronized(_ payload: [UInt8], encoding: UInt8) -> MusicLyrics? {
        guard payload.count >= 7, payload[4] == 2, payload[5] == 1 || payload[5] == 2 else { return nil }
        var cursor = 6
        guard terminatedText(payload, from: &cursor, encoding: encoding) != nil else { return nil }
        var cues: [MusicCue] = []
        while cursor < payload.count, cues.count < 10_000 {
            guard let line = terminatedText(payload, from: &cursor, encoding: encoding),
                  payload.count - cursor >= 4 else { break }
            let milliseconds = integer(payload[cursor..<(cursor + 4)])
            cursor += 4
            if let text = MusicLyrics.clean(line) {
                cues.append(.init(start: Double(milliseconds) / 1_000, end: nil, text: text))
            }
        }
        return cues.isEmpty ? nil : .timed(cues.sorted { $0.start < $1.start })
    }

    private static func terminatedText(_ bytes: [UInt8], from cursor: inout Int, encoding: UInt8) -> String? {
        let width = encoding == 1 || encoding == 2 ? 2 : 1
        var end = cursor
        while bytes.count - end >= width {
            if bytes[end..<(end + width)].allSatisfy({ $0 == 0 }) {
                let start = cursor
                cursor = end + width
                return decode(bytes[start..<end], encoding: encoding)
            }
            end += width
        }
        return nil
    }

    private static func decode(_ bytes: ArraySlice<UInt8>, encoding: UInt8) -> String? {
        String(bytes: bytes, encoding: encodings[Int(encoding)])
    }

    private static func syncSafe(_ bytes: ArraySlice<UInt8>) -> Int? {
        guard bytes.allSatisfy({ $0 < 0x80 }) else { return nil }
        return bytes.reduce(0) { ($0 << 7) | Int($1) }
    }

    private static func integer(_ bytes: ArraySlice<UInt8>) -> Int {
        bytes.reduce(0) { ($0 << 8) | Int($1) }
    }
}
