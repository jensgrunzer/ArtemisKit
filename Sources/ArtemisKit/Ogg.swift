// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import CVorbis
import Foundation

/// Decoded audio: interleaved 16-bit PCM.
public struct ArtemisPCM: Sendable {
    public let samples: [Int16]
    public let channels: Int
    public let sampleRate: Int

    public var frameCount: Int { channels > 0 ? samples.count / channels : 0 }
}

/// Decodes an Ogg Vorbis file (Artemis music, effects and voices).
public func decodeOggVorbis(_ data: Data) -> ArtemisPCM? {
    var channels: Int32 = 0
    var sampleRate: Int32 = 0
    var output: UnsafeMutablePointer<Int16>?
    let frames = data.withUnsafeBytes { bytes in
        stb_vorbis_decode_memory(bytes.bindMemory(to: UInt8.self).baseAddress, Int32(data.count), &channels, &sampleRate, &output)
    }
    guard frames > 0, let output else { return nil }
    defer { free(output) }
    let samples = Array(UnsafeBufferPointer(start: output, count: Int(frames) * Int(channels)))
    return ArtemisPCM(samples: samples, channels: Int(channels), sampleRate: Int(sampleRate))
}

/// Optional metadata from an Ogg Vorbis comment header (`TITLE`, `ARTIST`, `ALBUM`).
public struct ArtemisAudioMetadata: Sendable {
    public let title: String?
    public let artist: String?
    public let album: String?
}

/// Reads Vorbis comment tags from the second logical packet of an Ogg Vorbis stream.
public func readOggVorbisMetadata(_ data: Data) -> ArtemisAudioMetadata? {
    let bytes = [UInt8](data.prefix(262_144))
    var pos = 0
    var packetIndex = 0
    var currentPacket: [UInt8] = []
    var commentPacket: [UInt8]?

    while pos + 27 <= bytes.count {
        guard bytes[pos] == 0x4F, bytes[pos + 1] == 0x67,
              bytes[pos + 2] == 0x67, bytes[pos + 3] == 0x53 else { break }
        let segCount = Int(bytes[pos + 26])
        let headerEnd = pos + 27 + segCount
        guard headerEnd <= bytes.count else { break }

        var payloadPos = headerEnd
        for i in 0 ..< segCount {
            let lace = Int(bytes[pos + 27 + i])
            guard payloadPos + lace <= bytes.count else { return nil }
            if packetIndex == 1 {
                currentPacket.append(contentsOf: bytes[payloadPos ..< (payloadPos + lace)])
            }
            payloadPos += lace
            if lace < 255 {
                if packetIndex == 1 {
                    commentPacket = currentPacket
                    break
                }
                packetIndex += 1
                currentPacket.removeAll(keepingCapacity: true)
            }
        }
        if commentPacket != nil { break }
        pos = payloadPos
    }

    guard let pkt = commentPacket, pkt.count >= 11,
          pkt[0] == 3,
          pkt[1] == 0x76, pkt[2] == 0x6F, pkt[3] == 0x72,
          pkt[4] == 0x62, pkt[5] == 0x69, pkt[6] == 0x73 else { return nil }

    func readUInt32LE(_ offset: Int) -> Int? {
        guard offset + 4 <= pkt.count else { return nil }
        let v = UInt32(pkt[offset])
            | (UInt32(pkt[offset + 1]) << 8)
            | (UInt32(pkt[offset + 2]) << 16)
            | (UInt32(pkt[offset + 3]) << 24)
        return Int(exactly: v)
    }

    var cursor = 7
    guard let vendorLen = readUInt32LE(cursor), vendorLen >= 0 else { return nil }
    cursor += 4 + vendorLen
    guard let count = readUInt32LE(cursor), count >= 0 else { return nil }
    cursor += 4

    var tags: [String: String] = [:]
    for _ in 0 ..< min(count, 64) {
        guard let len = readUInt32LE(cursor), len >= 0, cursor + 4 + len <= pkt.count else { break }
        cursor += 4
        if let entry = String(bytes: pkt[cursor ..< (cursor + len)], encoding: .utf8),
           let eq = entry.firstIndex(of: "=") {
            let key = entry[..<eq].uppercased()
            let val = entry[entry.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !val.isEmpty { tags[key] = val }
        }
        cursor += len
    }

    let title = tags["TITLE"]
    let artist = tags["ARTIST"]
    let album = tags["ALBUM"]
    guard title != nil || artist != nil || album != nil else { return nil }
    return ArtemisAudioMetadata(title: title, artist: artist, album: album)
}
