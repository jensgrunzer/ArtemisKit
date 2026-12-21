// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if canImport(Compression)
import Compression
#endif
import Foundation

/// Windows Artemis binary save formats (`BOWX`, `BOWG`, `BOWS`) and RFC 1950 zlib helpers.
public enum ArtemisBOW {
    public enum Failure: Error, Equatable {
        case invalidMagic
        case unsupportedVersion(UInt32)
        case invalidZlibStream
        case decompressionFailed
        case compressionFailed
        case truncatedData
        case missingDirectory
    }

    public static func adler32(_ data: Data) -> UInt32 {
        var s1: UInt32 = 1
        var s2: UInt32 = 0
        for b in data {
            s1 = (s1 + UInt32(b)) % 65521
            s2 = (s2 + s1) % 65521
        }
        return (s2 << 16) | s1
    }

    public static func zlibDecompress(_ compressed: Data, uncompressedSize: Int) throws -> Data {
        if uncompressedSize == 0 { return Data() }
        #if canImport(Compression)
        guard compressed.count >= 6 else { throw Failure.invalidZlibStream }
        let cmf = compressed[compressed.startIndex]
        let flg = compressed[compressed.startIndex + 1]
        guard (cmf & 0x0F) == 8, ((UInt16(cmf) << 8) | UInt16(flg)) % 31 == 0 else {
            throw Failure.invalidZlibStream
        }
        let headerSize = (flg & 0x20) != 0 ? 6 : 2
        guard compressed.count > headerSize + 4 else { throw Failure.invalidZlibStream }
        let deflatePayload = compressed[(compressed.startIndex + headerSize) ..< (compressed.endIndex - 4)]

        var output = Data(count: uncompressedSize)
        let decodedCount = deflatePayload.withUnsafeBytes { srcBuf -> Int in
            guard let srcBase = srcBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return output.withUnsafeMutableBytes { dstBuf -> Int in
                guard let dstBase = dstBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    dstBase, uncompressedSize,
                    srcBase, deflatePayload.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard decodedCount == uncompressedSize else { throw Failure.decompressionFailed }
        return output
        #else
        throw Failure.decompressionFailed
        #endif
    }

    public static func zlibCompress(_ data: Data) throws -> Data {
        #if canImport(Compression)
        var result = Data([0x78, 0x9C])
        if data.isEmpty {
            result.append(contentsOf: [0x01, 0x00, 0x00, 0xFF, 0xFF])
        } else {
            let capacity = max(data.count + 128, Int(Double(data.count) * 1.05) + 128)
            var deflated = Data(count: capacity)
            let encodedCount = data.withUnsafeBytes { srcBuf -> Int in
                guard let srcBase = srcBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return deflated.withUnsafeMutableBytes { dstBuf -> Int in
                    guard let dstBase = dstBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_encode_buffer(
                        dstBase, capacity,
                        srcBase, data.count,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
            guard encodedCount > 0 else { throw Failure.compressionFailed }
            result.append(deflated.prefix(encodedCount))
        }
        var sum = adler32(data).bigEndian
        withUnsafeBytes(of: &sum) { result.append(contentsOf: $0) }
        return result
        #else
        throw Failure.compressionFailed
        #endif
    }

    // MARK: - BOWX (system.dat)

    public struct BOWXData: Equatable, Sendable {
        public var version: UInt32
        public var variables: [(key: String, value: Data)]
        public var trailer: Data // 24 bytes

        public init(version: UInt32 = 1003, variables: [(key: String, value: Data)], trailer: Data = Data(count: 24)) {
            self.version = version
            self.variables = variables
            self.trailer = trailer.count == 24 ? trailer : Data(count: 24)
        }

        public static func == (lhs: BOWXData, rhs: BOWXData) -> Bool {
            lhs.version == rhs.version &&
            lhs.trailer == rhs.trailer &&
            lhs.variables.count == rhs.variables.count &&
            zip(lhs.variables, rhs.variables).allSatisfy { $0.key == $1.key && $0.value == $1.value }
        }
    }

    public static func decodeBOWX(_ fileData: Data, encoding: String.Encoding = .utf8) throws -> BOWXData {
        let (version, payload) = try unwrapContainer(fileData, magic: "BOWX")
        var reader = Reader(payload)
        let count = Int(try reader.u32())
        var vars: [(key: String, value: Data)] = []
        vars.reserveCapacity(min(count, 4096))
        for _ in 0 ..< count {
            let kData = try reader.lenBytes()
            let key = String(data: kData, encoding: encoding) ?? String(decoding: kData, as: UTF8.self)
            let vData = try reader.lenBytes()
            vars.append((key, vData))
        }
        let trailer = reader.remaining >= 24 ? (try reader.bytes(24)) : Data(count: 24)
        return BOWXData(version: version, variables: vars, trailer: trailer)
    }

    public static func encodeBOWX(_ bowx: BOWXData, encoding: String.Encoding = .utf8) throws -> Data {
        var writer = Writer()
        writer.u32(UInt32(bowx.variables.count))
        for (key, value) in bowx.variables {
            writer.lenBytes(key.data(using: encoding) ?? Data(key.utf8))
            writer.lenBytes(value)
        }
        let trailerOff = UInt32(writer.data.count)
        if bowx.trailer.count == 24 {
            writer.data.append(bowx.trailer.prefix(20))
        } else {
            writer.u32(1); writer.u32(0); writer.u32(1); writer.u32(1); writer.u32(0)
        }
        writer.u32(trailerOff)
        return try wrapContainer(magic: "BOWX", version: bowx.version, payload: writer.data)
    }

    // MARK: - BOWG (saveg.dat)

    public struct BOWGReadScript: Equatable, Sendable {
        public var path: String
        public var values: [UInt32]

        public init(path: String, values: [UInt32]) {
            self.path = path
            self.values = values
        }
    }

    public struct BOWGData: Equatable, Sendable {
        public var version: UInt32
        public var readScripts: [BOWGReadScript]
        public var variables: [(key: String, value: Data)]
        public var trailer: Data // 32 bytes

        public init(version: UInt32 = 1003, readScripts: [BOWGReadScript] = [], variables: [(key: String, value: Data)], trailer: Data = Data(count: 32)) {
            self.version = version
            self.readScripts = readScripts
            self.variables = variables
            self.trailer = trailer.count == 32 ? trailer : Data(count: 32)
        }

        public static func == (lhs: BOWGData, rhs: BOWGData) -> Bool {
            lhs.version == rhs.version &&
            lhs.readScripts == rhs.readScripts &&
            lhs.trailer == rhs.trailer &&
            lhs.variables.count == rhs.variables.count &&
            zip(lhs.variables, rhs.variables).allSatisfy { $0.key == $1.key && $0.value == $1.value }
        }
    }

    public static func decodeBOWG(_ fileData: Data, encoding: String.Encoding = .utf8) throws -> BOWGData {
        let (version, payload) = try unwrapContainer(fileData, magic: "BOWG")
        guard payload.count >= 32 else { throw Failure.truncatedData }
        let varsOff = Int(readU32(payload, payload.count - 8))
        let trailerOff = Int(readU32(payload, payload.count - 4))
        guard varsOff >= 4, trailerOff >= varsOff, trailerOff + 32 <= payload.count else {
            throw Failure.missingDirectory
        }
        var readScripts: [BOWGReadScript] = []
        var prefixReader = Reader(Data(payload.prefix(varsOff)))
        let scriptCount = Int(try prefixReader.u32())
        readScripts.reserveCapacity(min(scriptCount, 4096))
        for _ in 0 ..< scriptCount {
            let path = try prefixReader.lenString(encoding)
            let cnt = Int(try prefixReader.u32())
            var vals: [UInt32] = []
            vals.reserveCapacity(min(cnt, 4096))
            for _ in 0 ..< cnt { vals.append(try prefixReader.u32()) }
            readScripts.append(BOWGReadScript(path: path, values: vals))
        }

        var varReader = Reader(Data(payload[varsOff ..< trailerOff]))
        let varCount = Int(try varReader.u32())
        var vars: [(key: String, value: Data)] = []
        vars.reserveCapacity(min(varCount, 4096))
        for _ in 0 ..< varCount {
            let kData = try varReader.lenBytes()
            let key = String(data: kData, encoding: encoding) ?? String(decoding: kData, as: UTF8.self)
            let vData = try varReader.lenBytes()
            vars.append((key, vData))
        }
        let trailer = Data(payload[trailerOff ..< (trailerOff + 32)])
        return BOWGData(version: version, readScripts: readScripts, variables: vars, trailer: trailer)
    }

    public static func encodeBOWG(_ bowg: BOWGData, encoding: String.Encoding = .utf8) throws -> Data {
        var writer = Writer()
        writer.u32(UInt32(bowg.readScripts.count))
        for s in bowg.readScripts {
            writer.lenString(s.path, encoding: encoding)
            writer.u32(UInt32(s.values.count))
            for v in s.values { writer.u32(v) }
        }
        let varsOffset = UInt32(writer.data.count)
        writer.u32(UInt32(bowg.variables.count))
        for (key, value) in bowg.variables {
            writer.lenBytes(key.data(using: encoding) ?? Data(key.utf8))
            writer.lenBytes(value)
        }
        let trailerOffset = UInt32(writer.data.count)
        if bowg.trailer.count == 32 {
            writer.data.append(bowg.trailer.prefix(24))
        } else {
            let sc = UInt32(bowg.readScripts.count)
            writer.u32(1); writer.u32(0); writer.u32(sc)
            writer.u32(1); writer.u32(0); writer.u32(sc)
        }
        writer.u32(varsOffset)
        writer.u32(trailerOffset)
        return try wrapContainer(magic: "BOWG", version: bowg.version, payload: writer.data)
    }

    // MARK: - Shared BOWS Tag / Stage Layer / Font Types

    public struct StageLayerTag: Equatable, Sendable {
        public var line: Int32
        public var name: String
        public var attributes: [(key: String, value: String)]

        public init(line: Int32 = -1, name: String, attributes: [(key: String, value: String)]) {
            self.line = line
            self.name = name
            self.attributes = attributes
        }

        public static func == (lhs: StageLayerTag, rhs: StageLayerTag) -> Bool {
            lhs.line == rhs.line &&
            lhs.name == rhs.name &&
            lhs.attributes.count == rhs.attributes.count &&
            zip(lhs.attributes, rhs.attributes).allSatisfy { $0.key == $1.key && $0.value == $1.value }
        }
    }

    public struct StageLayerRecord: Equatable, Sendable {
        public var id: String
        public var tags: [StageLayerTag]

        public init(id: String, tags: [StageLayerTag]) {
            self.id = id
            self.tags = tags
        }
    }

    public static func decodeStageLayers(_ section: Data, encoding: String.Encoding = .utf8) throws -> [StageLayerRecord] {
        var reader = Reader(section)
        let count = Int(try reader.u32())
        var layers: [StageLayerRecord] = []
        layers.reserveCapacity(min(count, 4096))
        for _ in 0 ..< count {
            let id = try reader.lenString(encoding)
            let tagCount = Int(try reader.u32())
            var tags: [StageLayerTag] = []
            tags.reserveCapacity(min(tagCount, 64))
            for _ in 0 ..< tagCount {
                let line = Int32(bitPattern: try reader.u32())
                let tagName = try reader.lenString(encoding)
                let attrCount = Int(try reader.u32())
                var attrs: [(key: String, value: String)] = []
                attrs.reserveCapacity(min(attrCount, 64))
                for _ in 0 ..< attrCount {
                    let k = try reader.lenString(encoding)
                    let v = try reader.lenString(encoding)
                    attrs.append((k, v))
                }
                tags.append(StageLayerTag(line: line, name: tagName, attributes: attrs))
            }
            if !id.isEmpty || !tags.isEmpty {
                layers.append(StageLayerRecord(id: id, tags: tags))
            }
        }
        return layers
    }

    public static func encodeStageLayers(_ layers: [StageLayerRecord], encoding: String.Encoding = .utf8) -> Data {
        let entries = layers.filter { !$0.id.isEmpty || !$0.tags.isEmpty }
        var writer = Writer()
        writer.u32(UInt32(entries.count + 1))
        writer.u32(0); writer.u32(0)
        for layer in entries {
            writer.lenString(layer.id, encoding: encoding)
            writer.u32(UInt32(layer.tags.count))
            for tag in layer.tags {
                writer.u32(UInt32(bitPattern: tag.line))
                writer.lenString(tag.name, encoding: encoding)
                writer.u32(UInt32(tag.attributes.count))
                for (k, v) in tag.attributes {
                    writer.lenString(k, encoding: encoding)
                    writer.lenString(v, encoding: encoding)
                }
            }
        }
        return writer.data
    }

    // MARK: - BOWS (saveXXXX.dat) Full Read & Write

    public struct BOWSData: Sendable {
        public var version: UInt32 = 1003
        public var sections: [UInt32: Data]
        public var fieldOrder: [UInt32]

        public init(version: UInt32 = 1003, sections: [UInt32: Data], fieldOrder: [UInt32]) {
            self.version = version
            self.sections = sections
            self.fieldOrder = fieldOrder
        }
    }

    public static func decodeBOWS(_ fileData: Data) throws -> BOWSData {
        let (version, payload) = try unwrapContainer(fileData, magic: "BOWS")
        guard payload.count >= 16 else { throw Failure.truncatedData }
        let footerOff = Int(readU32(payload, payload.count - 4))
        guard footerOff >= 0, footerOff + 4 <= payload.count - 4 else { throw Failure.missingDirectory }

        var reader = Reader(payload, offset: footerOff)
        let structCount = Int(try reader.u32())
        guard structCount >= 1 else { throw Failure.missingDirectory }
        var rootFields: [(fid: UInt32, off: Int)] = []
        for idx in 0 ..< structCount {
            _ = try reader.u32() // baseOff
            let fcnt = Int(try reader.u32())
            var fields: [(fid: UInt32, off: Int)] = []
            fields.reserveCapacity(min(fcnt, 256))
            for _ in 0 ..< fcnt {
                let fid = try reader.u32()
                let off = Int(try reader.u32())
                fields.append((fid, off))
            }
            if idx == structCount - 1 {
                rootFields = fields
            }
        }
        guard !rootFields.isEmpty else { throw Failure.missingDirectory }

        let sorted = rootFields.sorted { $0.off < $1.off }
        let uniqueOffs = Array(Set(sorted.map(\.off) + [footerOff])).sorted()
        var sections: [UInt32: Data] = [:]
        for (fid, off) in sorted {
            guard off >= 0, off <= footerOff else { throw Failure.truncatedData }
            let end = uniqueOffs.first(where: { $0 > off }) ?? footerOff
            sections[fid] = Data(payload[off ..< end])
        }
        return BOWSData(version: version, sections: sections, fieldOrder: sorted.map(\.fid))
    }

    private static func decodeFont(from reader: inout Reader, encoding: String.Encoding) throws -> ArtemisMessages.Font {
        var font = ArtemisMessages.Font()
        let align = try reader.u32()
        font.align = align == 0 ? "center" : (align == 1 ? "right" : "left")
        font.left = Double(Float(bitPattern: try reader.u32()))
        font.top = Double(Float(bitPattern: try reader.u32()))
        font.width = Double(Float(bitPattern: try reader.u32()))
        font.height = Double(Float(bitPattern: try reader.u32()))
        _ = try reader.bytes(12)
        _ = try reader.u8()
        _ = try reader.bytes(16)
        _ = try reader.u8()
        _ = try reader.bytes(16)
        let face = try reader.lenString(encoding)
        let ruby = try reader.lenString(encoding)
        font.face = face.isEmpty ? nil : face
        font.rubyFace = ruby.isEmpty ? nil : ruby
        font.size = Double(try reader.u32())
        _ = try reader.u32()
        font.outlineWidth = Double(try reader.u32())
        font.rubySize = Double(try reader.u32())
        _ = try reader.u32()
        let rOut = Double(try reader.u32())
        font.rubyOutlineWidth = rOut > 0 ? rOut : nil
        font.spaceTop = Double(Float(bitPattern: try reader.u32()))
        font.lineSpacing = Double(Float(bitPattern: try reader.u32()))
        font.spaceBottom = Double(Float(bitPattern: try reader.u32()))
        font.kerning = Double(Float(bitPattern: try reader.u32()))
        font.shadowDistance = Double(try reader.u32())
        font.color = try reader.u32()
        font.shadowColor = try reader.u32()
        font.outlineColor = try reader.u32()
        _ = try reader.u32()
        _ = try reader.u32()
        font.underline = (try reader.u8()) != 0
        _ = try reader.u8()
        _ = try reader.u32()
        return font
    }

    private static func decodeTag(from reader: inout Reader, encoding: String.Encoding) throws -> StageLayerTag {
        let line = Int32(bitPattern: try reader.u32())
        let name = try reader.lenString(encoding)
        let count = Int(try reader.u32())
        var attrs: [(key: String, value: String)] = []
        attrs.reserveCapacity(min(count, 64))
        for _ in 0 ..< count {
            let k = try reader.lenString(encoding)
            let v = try reader.lenString(encoding)
            attrs.append((k, v))
        }
        return StageLayerTag(line: line, name: name, attributes: attrs)
    }

    private struct ASBCmd {
        let isTag: Bool
        let tag: StageLayerTag
    }

    private static func parseASBCommands(_ data: Data, encoding: String.Encoding) -> [ASBCmd]? {
        guard data.count >= 9, data[data.startIndex] == 0x41, data[data.startIndex + 1] == 0x53,
              data[data.startIndex + 2] == 0x42, data[data.startIndex + 3] == 0x00 else { return nil }
        var pos = data.startIndex + 9
        func u32() -> UInt32? {
            guard pos + 4 <= data.endIndex else { return nil }
            let v = UInt32(data[pos]) | (UInt32(data[pos + 1]) << 8) | (UInt32(data[pos + 2]) << 16) | (UInt32(data[pos + 3]) << 24)
            pos += 4
            return v
        }
        func str() -> String? {
            guard let ln = u32() else { return nil }
            let n = Int(ln)
            guard n >= 0, pos + n + 1 <= data.endIndex else { return nil }
            let s = String(data: data[pos ..< pos + n], encoding: encoding) ?? String(decoding: data[pos ..< pos + n], as: UTF8.self)
            pos += n + 1
            return s
        }
        var cmds: [ASBCmd] = []
        while pos < data.endIndex {
            guard let kind = u32() else { break }
            if kind == 1 {
                guard str() != nil else { return nil }
                cmds.append(ASBCmd(isTag: false, tag: StageLayerTag(line: -1, name: "", attributes: [])))
            } else if kind == 0 {
                guard let name = str(), let line = u32(), let ac = u32() else { return nil }
                var attrs: [(String, String)] = []
                attrs.reserveCapacity(min(Int(ac), 32))
                for _ in 0 ..< ac {
                    guard let k = str(), let v = str() else { return nil }
                    attrs.append((k, v))
                }
                cmds.append(ASBCmd(isTag: true, tag: StageLayerTag(line: Int32(bitPattern: line), name: name, attributes: attrs)))
            } else {
                break
            }
        }
        return cmds
    }

    private static func tagIndexToCmdIndex(tagIndex: Int, file: String, fileSystem: ArtemisFileSystem?, encoding: String.Encoding) -> Int? {
        guard let fileSystem, file.lowercased().hasSuffix(".asb"),
              let data = try? fileSystem.data(file),
              let cmds = parseASBCommands(data, encoding: encoding) else { return nil }
        var ti = 0
        for (idx, c) in cmds.enumerated() where c.isTag {
            if ti == tagIndex { return idx }
            ti += 1
        }
        return cmds.count
    }

    private static func resolveASBFrame(_ frame: ArtemisSaveState.Frame, isTop: Bool, fileSystem: ArtemisFileSystem?, encoding: String.Encoding) -> (f2: UInt32, f4: UInt32, tag: StageLayerTag) {
        let empty = StageLayerTag(line: 0, name: "", attributes: [])
        guard let fileSystem, frame.file.lowercased().hasSuffix(".asb"),
              let data = try? fileSystem.data(frame.file),
              let cmds = parseASBCommands(data, encoding: encoding) else {
            return (isTop ? UInt32(max(0, frame.pc)) : 0,
                    isTop ? UInt32(max(0, frame.pc - 1)) : UInt32(max(0, frame.pc)),
                    empty)
        }
        var target = max(0, min(frame.pc, cmds.count))
        if !isTop, target < cmds.count, cmds[target].isTag, cmds[target].tag.name == "@" {
            target += 1
        }
        while target < cmds.count && !cmds[target].isTag { target += 1 }
        let tagIdx = cmds[..<target].reduce(0) { $0 + ($1.isTag ? 1 : 0) }
        if isTop {
            return (UInt32(target), UInt32(max(0, tagIdx)), empty)
        }
        let t = target < cmds.count ? cmds[target].tag : empty
        return (0, UInt32(tagIdx), t)
    }

    private static func decodeFrame(from reader: inout Reader, encoding: String.Encoding, isTop: Bool, fileSystem: ArtemisFileSystem? = nil) throws -> ArtemisSaveState.Frame? {
        let f1 = try reader.u32()
        let f2 = try reader.u32()
        let path = try reader.lenString(encoding)
        let f4 = try reader.u32()
        let localsCount = Int(try reader.u32())
        var locals: [String: String] = [:]
        for _ in 0 ..< localsCount {
            let k = try reader.lenString(encoding)
            let v = try reader.lenString(encoding)
            locals[k] = v
        }
        _ = try decodeTag(from: &reader, encoding: encoding)
        guard !path.isEmpty else { return nil }
        let pc: Int
        if isTop {
            pc = f2 > 0 ? Int(f2) : (tagIndexToCmdIndex(tagIndex: Int(f4), file: path, fileSystem: fileSystem, encoding: encoding) ?? Int(f4))
        } else {
            pc = tagIndexToCmdIndex(tagIndex: Int(f4), file: path, fileSystem: fileSystem, encoding: encoding) ?? Int(f4)
        }
        return ArtemisSaveState.Frame(file: path, pc: pc, locals: locals, isMacro: false, interrupt: false, rightClick: f1 == 0 && path.lowercased().contains("rclick"))
    }

    static func toSaveState(_ bows: BOWSData, encoding: String.Encoding = .utf8, fileSystem: ArtemisFileSystem? = nil) throws -> ArtemisSaveState {
        var frames: [ArtemisSaveState.Frame] = []
        if let d04 = bows.sections[0x04], d04.count >= 4 {
            var r = Reader(d04)
            let cnt = Int(try r.u32())
            for _ in 0 ..< cnt {
                if let f = try decodeFrame(from: &r, encoding: encoding, isTop: false, fileSystem: fileSystem) { frames.append(f) }
            }
        }
        if let d03 = bows.sections[0x03], !d03.isEmpty {
            var r = Reader(d03)
            if let f = try decodeFrame(from: &r, encoding: encoding, isTop: true, fileSystem: fileSystem) { frames.append(f) }
        }

        var variables: [String: String] = [:]
        var binaryVariables: [String: Data] = [:]
        if let d1e = bows.sections[0x1e], d1e.count >= 9 {
            var r = Reader(d1e)
            _ = try r.u32()
            _ = try r.u8()
            let varCount = Int(try r.u32())
            for _ in 0 ..< varCount {
                let kData = try r.lenBytes()
                let key = String(data: kData, encoding: encoding) ?? String(decoding: kData, as: UTF8.self)
                let vData = try r.lenBytes()
                if !vData.contains(0), let s = String(data: vData, encoding: encoding) ?? String(data: vData, encoding: .utf8) {
                    variables[key] = s
                } else {
                    binaryVariables[key] = vData
                }
            }
        }

        var currentMessage = "default"
        if let d0b = bows.sections[0x0b], d0b.count >= 4 {
            var r = Reader(d0b)
            currentMessage = try r.lenString(encoding)
        }
        var messageStack: [String] = []
        if let d0c = bows.sections[0x0c], d0c.count >= 8 {
            var r = Reader(d0c)
            _ = try r.u32()
            _ = try r.u32()
            while r.remaining >= 4 {
                messageStack.append(try r.lenString(encoding))
            }
        }
        var defaultFont = ArtemisMessages.Font()
        if let d3f = bows.sections[0x3f], d3f.count >= 140 {
            var r = Reader(d3f)
            defaultFont = try decodeFont(from: &r, encoding: encoding)
        }
        var layeredMap: [String: Bool] = [:]
        if let d0e = bows.sections[0x0e], d0e.count >= 4 {
            var r = Reader(d0e)
            let cnt = Int(try r.u32())
            for _ in 0 ..< cnt {
                let id = try r.lenString(encoding)
                let flag = (try r.u32()) != 0
                layeredMap[id] = flag
            }
        }
        var fontsByID: [String: ArtemisMessages.Font] = [:]
        var msgOrder: [String] = []
        if let d19 = bows.sections[0x19], d19.count >= 4 {
            var r = Reader(d19)
            let cnt = Int(try r.u32())
            for _ in 0 ..< cnt {
                let id = try r.lenString(encoding)
                let hasFont = try r.u32()
                msgOrder.append(id)
                if hasFont != 0 {
                    fontsByID[id] = try decodeFont(from: &r, encoding: encoding)
                }
            }
        }
        var msgTagsByID: [String: [StageLayerTag]] = [:]
        if let d18 = bows.sections[0x18], d18.count >= 4 {
            var r = Reader(d18)
            let cnt = Int(try r.u32())
            for _ in 0 ..< cnt {
                let id = try r.lenString(encoding)
                let tcnt = Int(try r.u32())
                var tags: [StageLayerTag] = []
                for _ in 0 ..< tcnt { tags.append(try decodeTag(from: &r, encoding: encoding)) }
                msgTagsByID[id] = tags
                if fontsByID[id] == nil && !msgOrder.contains(id) { msgOrder.append(id) }
            }
        }

        var messages: [ArtemisSaveState.Message] = []
        for id in msgOrder {
            let baseFont = fontsByID[id] ?? defaultFont
            var curFont = baseFont
            var fontStack: [ArtemisMessages.Font] = []
            var runs: [ArtemisMessages.Run] = []
            var links: [ArtemisMessages.Link] = []
            var activeRuby: String?
            var activeLink: Int?
            for tag in msgTagsByID[id] ?? [] {
                let attrs = Dictionary(tag.attributes, uniquingKeysWith: { _, b in b })
                switch tag.name {
                case "print":
                    let txt = attrs["data"] ?? ""
                    if !txt.isEmpty {
                        runs.append(ArtemisMessages.Run(text: txt, font: curFont, ruby: activeRuby, link: activeLink))
                    }
                case "rt":
                    let textNow = runs.map(\.text).joined()
                    if attrs["omitblankline"] == "1" && (textNow.isEmpty || textNow.hasSuffix("\n")) { break }
                    runs.append(ArtemisMessages.Run(text: "\n", font: curFont, ruby: nil, link: activeLink))
                case "font":
                    if attrs["stack"] != "0" { fontStack.append(curFont) }
                    if let c = attrs["color"] { curFont.color = ArtemisMessages.rgb(c) }
                    if let c = attrs["outlinecolor"] { curFont.outlineColor = ArtemisMessages.rgb(c) }
                    if let c = attrs["shadowcolor"] { curFont.shadowColor = ArtemisMessages.rgb(c) }
                    if let s = attrs["size"].flatMap(ArtemisValue.number(from:)) { curFont.size = s }
                    if let face = attrs["face"] { curFont.face = face }
                case "/font":
                    if let prev = fontStack.popLast() { curFont = prev }
                case "ruby":
                    activeRuby = attrs["text"]
                case "/ruby":
                    activeRuby = nil
                case "link":
                    links.append(ArtemisMessages.Link(attributes: attrs, enabled: true))
                    activeLink = links.count - 1
                case "/link":
                    activeLink = nil
                default:
                    break
                }
            }
            let combinedText = runs.map(\.text).joined()
            messages.append(ArtemisSaveState.Message(
                id: id,
                font: baseFont,
                text: combinedText,
                visible: true,
                pageHidden: false,
                runs: runs.isEmpty ? nil : runs,
                links: links.isEmpty ? nil : links,
                layered: layeredMap[id] ?? false
            ))
        }

        var layers: [ArtemisSaveState.Layer] = []
        var events: [String: [String: [String: String]]] = [:]
        if let d1a = bows.sections[0x1a], !d1a.isEmpty {
            let records = try decodeStageLayers(d1a, encoding: encoding)
            for rec in records {
                if rec.id.isEmpty && rec.tags.isEmpty { continue }
                var layer = ArtemisSaveState.Layer(
                    id: rec.id, file: nil, color: nil,
                    width: 0, height: 0, left: 0, top: 0, alpha: 255, xscale: 100, yscale: 100, rotate: 0,
                    anchorX: nil, anchorY: nil, visible: true, messageLayer: nil,
                    video: nil, videoLoops: nil, shader: nil, shaderValues: nil
                )
                var animeFrames: [ArtemisSaveState.SavedAnime.Frame] = []
                var animeLoop = -1
                var animeEnd: Double?
                var hasAnime = false

                for tag in rec.tags {
                    let attrs = Dictionary(tag.attributes, uniquingKeysWith: { _, b in b })
                    switch tag.name {
                    case "lyc":
                        layer.left = 0; layer.top = 0; layer.alpha = 255; layer.xscale = 100; layer.yscale = 100
                        layer.rotate = 0; layer.visible = true; layer.file = nil; layer.color = nil; layer.clip = nil
                        if let f = attrs["file"], !f.isEmpty { layer.file = f }
                        if let c = attrs["color"] {
                            layer.color = UInt32(c.replacingOccurrences(of: "0x", with: ""), radix: 16) ?? 0xFF00_0000
                        }
                        if let m = attrs["mask"], !m.isEmpty { layer.maskFile = m }
                        if let w = attrs["width"].flatMap(ArtemisValue.number(from:)) { layer.width = w }
                        if let h = attrs["height"].flatMap(ArtemisValue.number(from:)) { layer.height = h }
                        fallthrough
                    case "lyprop":
                        if let clip = attrs["clip"] {
                            let nums = clip.split(separator: ",").compactMap { ArtemisValue.number(from: String($0)) }
                            if nums.count == 4 { layer.clip = nums; layer.width = nums[2]; layer.height = nums[3] }
                        }
                        if let v = attrs["left"].flatMap(ArtemisValue.number(from:)) ?? attrs["x"].flatMap(ArtemisValue.number(from:)) { layer.left = v }
                        if let v = attrs["top"].flatMap(ArtemisValue.number(from:)) ?? attrs["y"].flatMap(ArtemisValue.number(from:)) { layer.top = v }
                        if let v = attrs["width"].flatMap(ArtemisValue.number(from:)) { layer.width = v }
                        if let v = attrs["height"].flatMap(ArtemisValue.number(from:)) { layer.height = v }
                        if let v = attrs["alpha"].flatMap(ArtemisValue.number(from:)) { layer.alpha = max(0, min(255, v)) }
                        if let v = attrs["xscale"].flatMap(ArtemisValue.number(from:)) { layer.xscale = v }
                        if let v = attrs["yscale"].flatMap(ArtemisValue.number(from:)) { layer.yscale = v }
                        if let v = attrs["rotate"].flatMap(ArtemisValue.number(from:)) ?? attrs["rotation"].flatMap(ArtemisValue.number(from:)) { layer.rotate = v }
                        if let v = attrs["anchorx"].flatMap(ArtemisValue.number(from:)) { layer.anchorX = v }
                        if let v = attrs["anchory"].flatMap(ArtemisValue.number(from:)) { layer.anchorY = v }
                        if let v = attrs["visible"] { layer.visible = v != "0" }
                        if let v = attrs["layermode"] { layer.blendMode = v.lowercased() }
                        if let v = attrs["negative"] { layer.negative = v == "1" }
                        if let v = attrs["grayscale"] { layer.grayscale = v == "1" }
                        if let v = attrs["colormultiply"] { layer.colorMultiply = ArtemisMessages.rgb(v) & 0xFFFFFF }
                        if let v = attrs["reversex"] { layer.reverseX = v == "1" }
                        if let v = attrs["reversey"] { layer.reverseY = v == "1" }
                        if let v = attrs["clickablethreshold"].flatMap(ArtemisValue.number(from:)) { layer.clickThreshold = v }
                        if let v = attrs["draggable"] { layer.draggable = v == "1" }
                        if let da = attrs["dragarea"] {
                            let nums = da.split(separator: ",").compactMap { ArtemisValue.number(from: String($0)) }
                            if nums.count == 4 { layer.dragArea = nums }
                        }
                        if let v = attrs["intermediate_render"] { layer.intermediateRender = v == "1" }
                        if let s = attrs["shader"] {
                            if s.isEmpty || s == "reset" {
                                layer.shader = nil; layer.shaderValues = nil; layer.shaderTextures = nil
                            } else {
                                layer.shader = s
                                var sv: [String: String] = [:]
                                for key in (attrs["shaderconstant"] ?? "").split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                                    sv[key] = attrs[key]
                                }
                                var st: [String: String] = [:]
                                for key in (attrs["shadertexture"] ?? "").split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                                    st[key] = attrs[key]
                                }
                                layer.shaderValues = sv
                                layer.shaderTextures = st.isEmpty ? nil : st
                            }
                        }
                    case "lyevent":
                        let kind = attrs["type"] ?? "click"
                        var evAttrs = attrs
                        evAttrs["id"] = nil; evAttrs["type"] = nil; evAttrs["mode"] = nil
                        evAttrs["__enabled"] = "1"
                        events[rec.id, default: [:]][kind] = evAttrs
                    case "anime":
                        hasAnime = true
                        let mode = attrs["mode"] ?? "init"
                        if mode == "init" {
                            animeLoop = attrs["loop"].flatMap { Int(saturating: ArtemisValue.number(from: $0) ?? -1) } ?? -1
                            var props = attrs
                            for k in ["id", "mode", "file", "mask", "time", "loop"] { props[k] = nil }
                            if let clip = props["clip"] {
                                let nums = clip.split(separator: ",").compactMap { ArtemisValue.number(from: String($0)) }
                                if nums.count == 4 { layer.clip = nums; layer.width = nums[2]; layer.height = nums[3] }
                            }
                            if let m = attrs["mask"] { layer.maskFile = m }
                            animeFrames = [.init(time: 0, file: attrs["file"] ?? "", properties: props)]
                        } else if mode == "add" {
                            var props = attrs
                            for k in ["id", "mode", "file", "mask", "time", "loop"] { props[k] = nil }
                            let t = attrs["time"].flatMap(ArtemisValue.number(from:)) ?? 0
                            animeFrames.append(.init(time: t, file: attrs["file"] ?? "", properties: props))
                        } else if mode == "end" {
                            let t = attrs["time"].flatMap(ArtemisValue.number(from:)) ?? 0
                            animeEnd = max(t, (animeFrames.last?.time ?? 0) + 1)
                        }
                    default:
                        break
                    }
                }
                if hasAnime {
                    layer.anime = .init(loop: animeLoop, endTime: animeEnd, frames: animeFrames)
                }
                if (layeredMap[rec.id] == true) || (layer.file == nil && layer.color == nil && fontsByID[rec.id] != nil) {
                    layer.messageLayer = rec.id
                }
                layers.append(layer)
            }
        }
        let stageLayeredIDs = Set(layers.compactMap(\.messageLayer))
        for i in messages.indices where stageLayeredIDs.contains(messages[i].id) {
            messages[i].layered = true
        }

        var keyHandlers: [String: [String: String]] = [:]
        if let d38 = bows.sections[0x38], d38.count >= 4 {
            var r = Reader(d38)
            let cnt = Int(try r.u32())
            for _ in 0 ..< cnt {
                let keyNum = try r.u32()
                let tag = try decodeTag(from: &r, encoding: encoding)
                keyHandlers[String(keyNum)] = Dictionary(tag.attributes, uniquingKeysWith: { _, b in b })
            }
        }

        var engineHandlers: [String: [String: String]] = [:]
        let engineMap: [(UInt32, String)] = [
            (0x28, "automodein"), (0x29, "automodeout"), (0x2a, "commandskipin"), (0x2b, "commandskipout"),
            (0x2c, "controlskipin"), (0x2d, "controlskipout"), (0x2e, "hidein"), (0x2f, "hideout"),
            (0x30, "backlogin"), (0x31, "backlogout"), (0x4d, "dirchg"),
        ]
        for (fid, name) in engineMap {
            if let sec = bows.sections[fid], sec.count > 12 {
                var r = Reader(sec)
                let tag = try decodeTag(from: &r, encoding: encoding)
                engineHandlers[name] = Dictionary(tag.attributes, uniquingKeysWith: { _, b in b })
            }
        }
        if let d53 = bows.sections[0x53], d53.count > 12 {
            var r = Reader(d53)
            let flag = try r.u32()
            _ = try r.u32()
            if flag != 0 {
                let tag = try decodeTag(from: &r, encoding: encoding)
                engineHandlers["windowbutton"] = Dictionary(tag.attributes, uniquingKeysWith: { _, b in b })
            }
        }

        var luaEvents: [String: String] = [:]
        let luaMap: [(UInt32, String)] = [
            (0x22, "onEnterFrame"), (0x26, "onClickWaitIn"), (0x32, "onClickWaitOut"),
            (0x45, "onSave"), (0x46, "onLoad"), (0x50, "onExSkipEnd"),
        ]
        for (fid, evName) in luaMap {
            if let sec = bows.sections[fid], sec.count >= 4 {
                var r = Reader(sec)
                let fn = try r.lenString(encoding)
                if !fn.isEmpty { luaEvents[evName] = fn }
            }
        }

        var rclickFile = "rclick.iet"
        if let d33 = bows.sections[0x33], d33.count >= 4 {
            var r = Reader(d33)
            rclickFile = try r.lenString(encoding)
        }
        var rclickAllowed = true
        if let d1c = bows.sections[0x1c], let b = d1c.first { rclickAllowed = b != 0 }
        var music: [String: String]?
        if let d1d = bows.sections[0x1d], d1d.count >= 12 {
            var r = Reader(d1d)
            let tag = try decodeTag(from: &r, encoding: encoding)
            if !tag.name.isEmpty {
                music = Dictionary(tag.attributes, uniquingKeysWith: { _, b in b })
            }
        }

        return ArtemisSaveState(
            frames: frames,
            variables: variables,
            binaryVariables: binaryVariables.isEmpty ? nil : binaryVariables,
            layers: layers,
            events: events,
            messages: messages,
            currentMessage: currentMessage,
            messageStack: messageStack,
            defaultFont: defaultFont,
            wait: "none",
            pendingText: nil,
            keyHandlers: keyHandlers,
            rightClickFile: rclickFile,
            rightClickAllowed: rclickAllowed,
            hideWindows: ["80", "81", "82", "90"],
            music: music,
            luaEventHandlers: luaEvents.isEmpty ? nil : luaEvents,
            engineHandlers: engineHandlers.isEmpty ? nil : engineHandlers
        )
    }

    // MARK: - BOWS Encoder

    private struct ReflectionWriter {
        var writer = Writer()
        var structs: [(base: Int, fields: [(fid: UInt32, off: Int)])] = []

        mutating func writeTag(_ tag: StageLayerTag, encoding: String.Encoding) {
            let base = writer.data.count
            var fields: [(UInt32, Int)] = []
            fields.append((2, writer.data.count)); writer.u32(UInt32(bitPattern: tag.line))
            fields.append((3, writer.data.count)); writer.lenString(tag.name, encoding: encoding)
            fields.append((4, writer.data.count)); writer.u32(UInt32(tag.attributes.count))
            for (k, v) in tag.attributes {
                writer.lenString(k, encoding: encoding)
                writer.lenString(v, encoding: encoding)
            }
            structs.append((base, fields))
        }

        mutating func writeFrame(_ frame: ArtemisSaveState.Frame, isTop: Bool, encoding: String.Encoding, fileSystem: ArtemisFileSystem? = nil) {
            let base = writer.data.count
            var fields: [(UInt32, Int)] = []
            let f1: UInt32 = isTop ? 0 : 1
            let resolved = ArtemisBOW.resolveASBFrame(frame, isTop: isTop, fileSystem: fileSystem, encoding: encoding)
            fields.append((1, writer.data.count)); writer.u32(f1)
            fields.append((2, writer.data.count)); writer.u32(resolved.f2)
            fields.append((3, writer.data.count)); writer.lenString(frame.file, encoding: encoding)
            fields.append((4, writer.data.count)); writer.u32(resolved.f4)
            let savedLocals = frame.locals.filter { !$0.key.hasPrefix("t.") }
            fields.append((6, writer.data.count)); writer.u32(UInt32(savedLocals.count))
            for k in savedLocals.keys.sorted() {
                writer.lenString(k, encoding: encoding)
                writer.lenString(savedLocals[k] ?? "", encoding: encoding)
            }
            fields.append((8, writer.data.count))
            writeTag(resolved.tag, encoding: encoding)
            structs.append((base, fields))
        }

        mutating func writeFont(_ font: ArtemisMessages.Font, encoding: String.Encoding, f31: UInt8 = 0, f36: UInt32 = 1) {
            let base = writer.data.count
            var fields: [(UInt32, Int)] = []
            let alignVal: UInt32 = font.align == "center" ? 0 : (font.align == "right" ? 1 : 2)
            fields.append((35, writer.data.count)); writer.u32(alignVal)
            fields.append((3, writer.data.count)); writer.f32(font.left)
            fields.append((4, writer.data.count)); writer.f32(font.top)
            fields.append((5, writer.data.count)); writer.f32(font.width)
            fields.append((6, writer.data.count)); writer.f32(font.height)
            fields.append((10, writer.data.count)); writer.f32(1.0)
            fields.append((7, writer.data.count)); writer.f32(0.0)
            fields.append((8, writer.data.count)); writer.f32(0.0)
            fields.append((9, writer.data.count)); writer.u8(1)
            fields.append((11, writer.data.count)); writer.f32(1.0)
            fields.append((12, writer.data.count)); writer.f32(1.0)
            fields.append((13, writer.data.count)); writer.f32(0.0)
            fields.append((14, writer.data.count)); writer.f32(0.0)
            fields.append((15, writer.data.count)); writer.u8(1)
            fields.append((16, writer.data.count)); writer.f32(1.0)
            fields.append((17, writer.data.count)); writer.f32(1.0)
            fields.append((18, writer.data.count)); writer.f32(1.0)
            fields.append((19, writer.data.count)); writer.f32(0.0)
            fields.append((1, writer.data.count)); writer.lenString(font.face ?? "", encoding: encoding)
            fields.append((2, writer.data.count)); writer.lenString(font.rubyFace ?? "", encoding: encoding)
            fields.append((20, writer.data.count)); writer.u32(UInt32(max(0, Int(font.size.rounded()))))
            fields.append((37, writer.data.count)); writer.u32(0)
            fields.append((38, writer.data.count)); writer.u32(UInt32(max(0, Int(font.outlineWidth.rounded()))))
            fields.append((21, writer.data.count)); writer.u32(UInt32(max(0, Int(font.rubySize.rounded()))))
            fields.append((39, writer.data.count)); writer.u32(0)
            let rOut = font.rubyOutlineWidth ?? 0
            fields.append((40, writer.data.count)); writer.u32(UInt32(max(0, Int(rOut.rounded()))))
            fields.append((22, writer.data.count)); writer.f32(font.spaceTop)
            fields.append((23, writer.data.count)); writer.f32(font.lineSpacing)
            fields.append((24, writer.data.count)); writer.f32(font.spaceBottom)
            fields.append((33, writer.data.count)); writer.f32(font.kerning)
            fields.append((34, writer.data.count)); writer.u32(UInt32(max(0, Int(font.shadowDistance.rounded()))))
            fields.append((25, writer.data.count)); writer.u32(font.color & 0x00FF_FFFF)
            fields.append((26, writer.data.count)); writer.u32(font.shadowColor & 0x00FF_FFFF)
            fields.append((27, writer.data.count)); writer.u32(font.outlineColor & 0x00FF_FFFF)
            fields.append((28, writer.data.count)); writer.u32(0)
            fields.append((29, writer.data.count)); writer.u32(0)
            fields.append((30, writer.data.count)); writer.u8(font.underline ? 1 : 0)
            fields.append((31, writer.data.count)); writer.u8(f31)
            fields.append((36, writer.data.count)); writer.u32(f36)
            structs.append((base, fields))
        }
    }

    static func encodeBOWS(from state: ArtemisSaveState, template: BOWSData?, encoding: String.Encoding = .utf8, fileSystem: ArtemisFileSystem? = nil) throws -> Data {
        var rw = ReflectionWriter()
        var rootFields: [(fid: UInt32, off: Int)] = []

        func emit(_ fid: UInt32, _ body: (inout ReflectionWriter) -> Void) {
            rootFields.append((fid, rw.writer.data.count))
            body(&rw)
        }
        func emitRaw(_ fid: UInt32, fallback: Data) {
            emit(fid) { $0.writer.data.append(template?.sections[fid] ?? fallback) }
        }

        emitRaw(0x01, fallback: Data([0]))
        emitRaw(0x48, fallback: Data([0]))
        emit(0x13) { w in
            w.writer.u32(2); w.writer.u32(0)
            let b0 = w.writer.data.count; w.writer.u8(0); w.writer.u32(0)
            w.structs.append((b0, [(1, b0), (2, b0 + 1)]))
            w.writer.lenString(state.currentMessage, encoding: encoding)
            let b1 = w.writer.data.count; w.writer.u8(0); w.writer.u32(0)
            w.structs.append((b1, [(1, b1), (2, b1 + 1)]))
        }
        emitRaw(0x02, fallback: Data([0]))
        emitRaw(0x49, fallback: Data([0]))
        emitRaw(0x4a, fallback: Data([0]))
        emitRaw(0x24, fallback: Data([0, 0, 0, 0]))
        emitRaw(0x47, fallback: Data([0]))

        let topFrame = state.frames.last ?? ArtemisSaveState.Frame(file: "system/first.iet", pc: 0, locals: [:], isMacro: false, interrupt: false, rightClick: false)
        let bottomFrames = Array(state.frames.dropLast())
        emit(0x03) { w in w.writeFrame(topFrame, isTop: true, encoding: encoding, fileSystem: fileSystem) }
        emit(0x04) { w in
            w.writer.u32(UInt32(bottomFrames.count))
            for f in bottomFrames { w.writeFrame(f, isTop: false, encoding: encoding, fileSystem: fileSystem) }
        }
        emitRaw(0x06, fallback: Data([0]))
        emit(0x33) { $0.writer.lenString(state.rightClickFile, encoding: encoding) }
        emitRaw(0x07, fallback: Data([0]))
        emitRaw(0x08, fallback: Data(count: 4))
        emitRaw(0x05, fallback: Data([1, 0, 0, 0]))
        emitRaw(0x09, fallback: Data(count: 4))
        emitRaw(0x27, fallback: Data(count: 4))
        emitRaw(0x39, fallback: Data([1]))
        emitRaw(0x3a, fallback: Data([1]))
        emitRaw(0x23, fallback: Data([1, 0, 0, 0, 0, 0, 0, 0]))
        emitRaw(0x44, fallback: Data([0]))
        emitRaw(0x51, fallback: Data(count: 4))
        emitRaw(0x52, fallback: Data(count: 4))

        emit(0x0b) { $0.writer.lenString(state.currentMessage, encoding: encoding) }
        emit(0x0c) { w in
            w.writer.u32(3); w.writer.u32(0)
            for s in state.messageStack { w.writer.lenString(s, encoding: encoding) }
        }
        emit(0x3f) { w in w.writeFont(state.defaultFont, encoding: encoding, f31: 1, f36: 0) }
        emit(0x0d) { w in
            if let t = template?.sections[0x0d] { _ = try? copyStyleSection(t, writer: &w, encoding: encoding) }
            else { w.writer.u32(0) }
        }
        emit(0x0e) { w in
            w.writer.u32(UInt32(state.messages.count))
            for m in state.messages {
                w.writer.lenString(m.id, encoding: encoding)
                w.writer.u32(0)
            }
        }
        emit(0x3b) { w in
            if let t = template?.sections[0x3b] { _ = try? copyStyleSection(t, writer: &w, encoding: encoding) }
            else { w.writer.u32(0) }
        }
        emit(0x3c) { w in
            if let t = template?.sections[0x3c] { _ = try? copyStyleSection(t, writer: &w, encoding: encoding) }
            else { w.writer.u32(0) }
        }
        emitRaw(0x0f, fallback: Data([0]))
        emitRaw(0x10, fallback: Data(count: 4))
        emit(0x3e) { $0.writer.lenString("backlog", encoding: encoding) }
        emitRaw(0x34, fallback: Data([0]))
        emitRaw(0x3d, fallback: Data([1]))
        emitRaw(0x11, fallback: Data([0]))
        emitRaw(0x25, fallback: Data(count: 4))
        emit(0x14) { w in
            let base = w.writer.data.count
            let bytes = template?.sections[0x14] ?? Data([1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
            w.writer.data.append(bytes)
            if bytes.count >= 13 {
                w.structs.append((base + 8, [(1, base + 8), (2, base + 9)]))
            }
        }
        emit(0x12) { w in
            if let t = template?.sections[0x12], t.count >= 24 {
                _ = try? copy12GlyphSection(t, writer: &w, encoding: encoding)
            } else {
                w.writer.u32(0)
            }
        }
        emitRaw(0x4f, fallback: Data(count: 4))

        emit(0x38) { w in
            let numeric = state.keyHandlers.compactMap { k, v -> (UInt32, [String: String])? in
                guard let n = UInt32(k) else { return nil }
                return (n, v)
            }.sorted { $0.0 < $1.0 }
            w.writer.u32(UInt32(numeric.count))
            for (kNum, attrs) in numeric {
                w.writer.u32(kNum)
                let sortedAttrs = attrs.keys.sorted().map { ($0, attrs[$0] ?? "") }
                w.writeTag(StageLayerTag(line: -1, name: "setonpush", attributes: sortedAttrs), encoding: encoding)
            }
        }

        emitRaw(0x4e, fallback: Data(count: 4))
        let eh = state.engineHandlers ?? [:]
        let engineList: [(UInt32, String)] = [
            (0x28, "automodein"), (0x29, "automodeout"), (0x2a, "commandskipin"), (0x2b, "commandskipout"),
            (0x2c, "controlskipin"), (0x2d, "controlskipout"), (0x2e, "hidein"), (0x2f, "hideout"),
            (0x30, "backlogin"), (0x31, "backlogout"),
        ]
        for (fid, name) in engineList {
            emit(fid) { w in
                if let attrs = eh[name], !attrs.isEmpty {
                    w.writeTag(StageLayerTag(line: -1, name: "seton" + name, attributes: attrs.keys.sorted().map { ($0, attrs[$0] ?? "") }), encoding: encoding)
                } else {
                    w.writeTag(StageLayerTag(line: 0, name: "", attributes: []), encoding: encoding)
                }
            }
        }
        emit(0x53) { w in
            if let attrs = eh["windowbutton"], !attrs.isEmpty {
                w.writer.u32(1); w.writer.u32(0)
                w.writeTag(StageLayerTag(line: -1, name: "setonwindowbutton", attributes: attrs.keys.sorted().map { ($0, attrs[$0] ?? "") }), encoding: encoding)
            } else {
                w.writeTag(StageLayerTag(line: 0, name: "", attributes: []), encoding: encoding)
            }
        }
        emit(0x4d) { w in
            if let t = template?.sections[0x4d], t.count > 12 { w.writer.data.append(t) }
            else { w.writeTag(StageLayerTag(line: 0, name: "", attributes: []), encoding: encoding) }
        }
        emit(0x21) { w in
            if let t = template?.sections[0x21], t.count > 12 { w.writer.data.append(t) }
            else { w.writeTag(StageLayerTag(line: 0, name: "", attributes: []), encoding: encoding) }
        }

        let lh = state.luaEventHandlers ?? [:]
        let luaList: [(UInt32, String)] = [
            (0x22, "onEnterFrame"), (0x26, "onClickWaitIn"), (0x32, "onClickWaitOut"),
            (0x45, "onSave"), (0x46, "onLoad"),
        ]
        for (fid, name) in luaList {
            emit(fid) { w in
                let fn = lh[name] ?? ""
                if fn.isEmpty, let t = template?.sections[fid] {
                    w.writer.data.append(t)
                } else {
                    w.writer.lenString(fn, encoding: encoding)
                }
            }
        }
        emitRaw(0x54, fallback: Data(count: 4))
        emit(0x50) { w in
            let fn = lh["onExSkipEnd"] ?? ""
            if fn.isEmpty, let t = template?.sections[0x50] {
                w.writer.data.append(t)
            } else {
                w.writer.lenString(fn, encoding: encoding)
            }
        }

        emit(0x18) { w in
            w.writer.u32(UInt32(state.messages.count))
            for m in state.messages {
                w.writer.lenString(m.id, encoding: encoding)
                var tags: [StageLayerTag] = []
                let runs = m.runs ?? (m.text.isEmpty ? [] : [ArtemisMessages.Run(text: m.text, font: m.font, ruby: nil, link: nil)])
                for r in runs {
                    let lines = r.text.components(separatedBy: "\n")
                    for (idx, line) in lines.enumerated() {
                        if !line.isEmpty { tags.append(StageLayerTag(line: -1, name: "print", attributes: [("data", line)])) }
                        if idx + 1 < lines.count { tags.append(StageLayerTag(line: -1, name: "rt", attributes: [("omitblankline", "1")])) }
                    }
                }
                w.writer.u32(UInt32(tags.count))
                for t in tags { w.writeTag(t, encoding: encoding) }
            }
        }

        emit(0x19) { w in
            w.writer.u32(UInt32(state.messages.count))
            for m in state.messages {
                w.writer.lenString(m.id, encoding: encoding)
                w.writer.u32(1)
                w.writeFont(m.font, encoding: encoding, f31: (m.layered ?? false) ? 1 : 0, f36: m.id.hasPrefix("basefont.") ? 0 : 1)
            }
        }

        for fid: UInt32 in [0x42, 0x43, 0x4b, 0x4c] {
            emit(fid) { w in
                if let t = template?.sections[fid] { _ = try? copyTaggedListSection(t, writer: &w, encoding: encoding) }
                else { w.writer.u32(0) }
            }
        }

        let messageIDs = Set(state.messages.map(\.id))
        emit(0x1a) { w in
            let layersToWrite = state.layers.filter { layer in
                if layer.id.isEmpty { return false }
                if messageIDs.contains(layer.id), layer.file == nil, layer.color == nil, layer.anime == nil { return false }
                return true
            }
            w.writer.u32(UInt32(layersToWrite.count + 1))
            w.writer.u32(0); w.writer.u32(0)
            for layer in layersToWrite {
                w.writer.lenString(layer.id, encoding: encoding)
                var tags: [StageLayerTag] = []
                if let f = layer.file, layer.anime == nil {
                    var lycAttrs = [("file", f), ("id", layer.id)]
                    if let m = layer.maskFile { lycAttrs.append(("mask", m)) }
                    tags.append(StageLayerTag(line: -1, name: "lyc", attributes: lycAttrs))
                } else if let c = layer.color {
                    var lycAttrs = [("color", String(format: "0x%06X", c & 0x00FF_FFFF)), ("file", ""), ("height", ArtemisValue.format(layer.height)), ("id", layer.id), ("width", ArtemisValue.format(layer.width))]
                    if let m = layer.maskFile { lycAttrs.append(("mask", m)) }
                    tags.append(StageLayerTag(line: -1, name: "lyc", attributes: lycAttrs))
                }
                if let a = layer.anime {
                    for (idx, fr) in a.frames.enumerated() {
                        var attrs: [(String, String)] = []
                        if let clip = layer.clip, clip.count == 4, idx == 0 {
                            attrs.append(("clip", clip.map(ArtemisValue.format).joined(separator: ",")))
                        }
                        if !fr.file.isEmpty { attrs.append(("file", fr.file)) }
                        attrs.append(("id", layer.id))
                        attrs.append(("mode", idx == 0 ? "init" : "add"))
                        if idx > 0 { attrs.append(("time", ArtemisValue.format(fr.time))) }
                        if idx == 0 && a.loop != -1 { attrs.append(("loop", String(a.loop))) }
                        tags.append(StageLayerTag(line: -1, name: "anime", attributes: attrs))
                    }
                    tags.append(StageLayerTag(line: -1, name: "anime", attributes: [("id", layer.id), ("mode", "end"), ("time", ArtemisValue.format(a.endTime ?? 0))]))
                } else {
                    var propAttrs: [(String, String)] = []
                    if let ax = layer.anchorX { propAttrs.append(("anchorx", ArtemisValue.format(ax))) }
                    if let ay = layer.anchorY { propAttrs.append(("anchory", ArtemisValue.format(ay))) }
                    if layer.alpha != 255 { propAttrs.append(("alpha", ArtemisValue.format(layer.alpha))) }
                    if let clip = layer.clip, clip.count == 4 { propAttrs.append(("clip", clip.map(ArtemisValue.format).joined(separator: ","))) }
                    if let ct = layer.clickThreshold { propAttrs.append(("clickablethreshold", ArtemisValue.format(ct))) }
                    if let bm = layer.blendMode { propAttrs.append(("layermode", bm)) }
                    if layer.negative == true { propAttrs.append(("negative", "1")) }
                    if layer.grayscale == true { propAttrs.append(("grayscale", "1")) }
                    if let cm = layer.colorMultiply { propAttrs.append(("colormultiply", String(format: "0x%06X", cm))) }
                    if layer.reverseX == true { propAttrs.append(("reversex", "1")) }
                    if layer.reverseY == true { propAttrs.append(("reversey", "1")) }
                    if layer.draggable == true { propAttrs.append(("draggable", "1")) }
                    if let da = layer.dragArea, da.count == 4 { propAttrs.append(("dragarea", da.map(ArtemisValue.format).joined(separator: ","))) }
                    if layer.intermediateRender == true { propAttrs.append(("intermediate_render", "1")) }
                    propAttrs.append(("id", layer.id))
                    if layer.left != 0 { propAttrs.append(("left", ArtemisValue.format(layer.left))) }
                    if layer.top != 0 { propAttrs.append(("top", ArtemisValue.format(layer.top))) }
                    if layer.rotate != 0 { propAttrs.append(("rotate", ArtemisValue.format(layer.rotate))) }
                    if layer.xscale != 100 { propAttrs.append(("xscale", ArtemisValue.format(layer.xscale))) }
                    if layer.yscale != 100 { propAttrs.append(("yscale", ArtemisValue.format(layer.yscale))) }
                    if let sh = layer.shader {
                        propAttrs.append(("shader", sh))
                        if let sv = layer.shaderValues, !sv.isEmpty {
                            let keys = sv.keys.sorted()
                            propAttrs.append(("shaderconstant", keys.joined(separator: ",")))
                            for k in keys { propAttrs.append((k, sv[k] ?? "")) }
                        }
                        if let st = layer.shaderTextures, !st.isEmpty {
                            let keys = st.keys.sorted()
                            propAttrs.append(("shadertexture", keys.joined(separator: ",")))
                            for k in keys { propAttrs.append((k, st[k] ?? "")) }
                        }
                    }
                    propAttrs.append(("visible", layer.visible ? "1" : "0"))
                    if layer.id != "-273" {
                        tags.append(StageLayerTag(line: -1, name: "lyprop", attributes: propAttrs))
                    }
                }
                if let evs = state.events[layer.id] {
                    for evType in evs.keys.sorted() {
                        var evAttrs = evs[evType] ?? [:]
                        if evAttrs["__enabled"] == "0" { continue }
                        evAttrs["__enabled"] = nil
                        evAttrs["id"] = layer.id
                        evAttrs["mode"] = "init"
                        evAttrs["type"] = evType
                        let ordered = evAttrs.keys.sorted().map { ($0, evAttrs[$0] ?? "") }
                        tags.append(StageLayerTag(line: -1, name: "lyevent", attributes: ordered))
                    }
                }
                w.writer.u32(UInt32(tags.count))
                for t in tags { w.writeTag(t, encoding: encoding) }
            }
        }

        emit(0x35) { w in
            if let t = template?.sections[0x35] { _ = try? copy35Section(t, writer: &w, encoding: encoding) }
            else { w.writer.u32(0) }
        }
        emit(0x1c) { $0.writer.u8(1) }
        emit(0x1d) { w in
            if let m = state.music, !m.isEmpty {
                w.writeTag(StageLayerTag(line: -1, name: "splay", attributes: m.keys.sorted().map { ($0, m[$0] ?? "") }), encoding: encoding)
            } else {
                w.writeTag(StageLayerTag(line: 0, name: "", attributes: []), encoding: encoding)
            }
        }
        emit(0x41) { w in
            let base = w.writer.data.count
            w.structs.append((base, [(1, base)]))
            w.writer.u32(17)
            for i: UInt32 in 0 ..< 17 { w.writer.u32(i); w.writer.u32(0) }
        }

        emit(0x1e) { w in
            var allVars: [(String, Data)] = []
            let bin = state.binaryVariables ?? [:]
            for k in state.variables.keys.sorted() {
                if bin[k] != nil || k == "sc.width" || k == "sc.height" || k == "os.name" { continue }
                allVars.append((k, (state.variables[k] ?? "").data(using: encoding) ?? Data((state.variables[k] ?? "").utf8)))
            }
            for k in bin.keys.sorted() {
                if let d = bin[k] { allVars.append((k, d)) }
            }
            let base1 = w.writer.data.count
            let f1Off = base1
            w.writer.u32(1); w.writer.u8(0x27)
            let f2Off = w.writer.data.count
            w.writer.u32(UInt32(allVars.count))
            for (k, v) in allVars {
                w.writer.lenBytes(k.data(using: encoding) ?? Data(k.utf8))
                w.writer.lenBytes(v)
            }
            let f3Off = w.writer.data.count
            w.writer.u32(1)
            let sub0Base = w.writer.data.count
            w.writer.u32(0); w.writer.u32(0); w.writer.u32(0)
            w.structs.append((sub0Base, [(1, sub0Base), (2, sub0Base + 4), (3, sub0Base + 8)]))
            w.structs.append((base1, [(1, f1Off), (2, f2Off), (3, f3Off)]))
        }

        emit(0x40) { w in
            w.writer.u32(UInt32(state.messages.count))
            for m in state.messages { w.writer.lenString(m.id, encoding: encoding) }
        }

        emit(0x1f) { w in
            let base = w.writer.data.count
            var fields: [(UInt32, Int)] = [(7, base)]
            for i: UInt32 in 1 ... 6 { fields.append((i, base + Int(i) * 4)) }
            w.writer.data.append(Data(count: 28))
            w.structs.append((base, fields))
        }

        let footerOff = UInt32(rw.writer.data.count)
        let totalStructs = UInt32(rw.structs.count + 1)
        rw.writer.u32(totalStructs)
        for s in rw.structs {
            rw.writer.u32(UInt32(s.base))
            rw.writer.u32(UInt32(s.fields.count))
            for (fid, off) in s.fields {
                rw.writer.u32(fid)
                rw.writer.u32(UInt32(off))
            }
        }
        rw.writer.u32(0)
        rw.writer.u32(UInt32(rootFields.count))
        for (fid, off) in rootFields {
            rw.writer.u32(fid)
            rw.writer.u32(UInt32(off))
        }
        rw.writer.u32(footerOff)
        return try wrapContainer(magic: "BOWS", version: 1003, payload: rw.writer.data)
    }

    private static func copyTaggedListSection(_ data: Data, writer: inout ReflectionWriter, encoding: String.Encoding) throws {
        var r = Reader(data)
        let cnt = Int(try r.u32())
        writer.writer.u32(UInt32(cnt))
        for _ in 0 ..< cnt {
            let id = try r.lenString(encoding)
            writer.writer.lenString(id, encoding: encoding)
            let tag = try decodeTag(from: &r, encoding: encoding)
            writer.writeTag(tag, encoding: encoding)
        }
    }

    private static func copyStyleSection(_ data: Data, writer: inout ReflectionWriter, encoding: String.Encoding) throws {
        var r = Reader(data)
        let cnt = Int(try r.u32())
        writer.writer.u32(UInt32(cnt))
        for _ in 0 ..< cnt {
            writer.writer.lenString(try r.lenString(encoding), encoding: encoding)
            let has = try r.u32()
            writer.writer.u32(has)
            if has != 0 {
                let base = writer.writer.data.count
                let chunk = try r.bytes(31)
                writer.writer.data.append(chunk)
                writer.structs.append((base, [
                    (10, base), (5, base + 4), (8, base + 8), (4, base + 9), (3, base + 13),
                    (7, base + 17), (6, base + 21), (9, base + 25), (2, base + 26), (1, base + 30)
                ]))
            }
        }
    }

    private static func copy12GlyphSection(_ data: Data, writer: inout ReflectionWriter, encoding: String.Encoding) throws {
        var r = Reader(data)
        let cnt = Int(try r.u32())
        writer.writer.u32(UInt32(cnt))
        for _ in 0 ..< cnt {
            writer.writer.lenString(try r.lenString(encoding), encoding: encoding)
            let base = writer.writer.data.count
            var fields: [(UInt32, Int)] = []
            fields.append((1, writer.writer.data.count)); writer.writer.u8(try r.u8())
            fields.append((2, writer.writer.data.count)); writer.writer.u8(try r.u8())
            fields.append((3, writer.writer.data.count)); writer.writer.u8(try r.u8())
            fields.append((4, writer.writer.data.count)); writer.writer.lenString(try r.lenString(encoding), encoding: encoding)
            fields.append((5, writer.writer.data.count)); writer.writer.lenString(try r.lenString(encoding), encoding: encoding)
            fields.append((6, writer.writer.data.count)); writer.writer.u32(try r.u32())
            fields.append((7, writer.writer.data.count)); writer.writer.u32(try r.u32())
            fields.append((8, writer.writer.data.count)); writer.writer.u32(try r.u32())
            fields.append((9, writer.writer.data.count)); writer.writer.u32(try r.u32())
            writer.structs.append((base, fields))
        }
    }

    private static func copy35Section(_ data: Data, writer: inout ReflectionWriter, encoding: String.Encoding) throws {
        var r = Reader(data)
        let cnt = Int(try r.u32())
        writer.writer.u32(UInt32(cnt))
        for _ in 0 ..< cnt {
            writer.writer.lenString(try r.lenString(encoding), encoding: encoding)
            let base = writer.writer.data.count
            writer.writer.data.append(try r.bytes(12))
            writer.structs.append((base, [(2, base), (3, base + 4), (4, base + 8)]))
        }
    }

    // MARK: - Container Helpers

    public static func unwrapContainer(_ fileData: Data, magic: String) throws -> (version: UInt32, payload: Data) {
        guard fileData.count >= 12 else { throw Failure.truncatedData }
        let magicBytes = Array(magic.utf8)
        guard magicBytes.count == 4,
              fileData[fileData.startIndex] == magicBytes[0],
              fileData[fileData.startIndex + 1] == magicBytes[1],
              fileData[fileData.startIndex + 2] == magicBytes[2],
              fileData[fileData.startIndex + 3] == magicBytes[3] else {
            throw Failure.invalidMagic
        }
        let version = readU32(fileData, 4)
        guard version == 1003 else { throw Failure.unsupportedVersion(version) }
        let uncompSize = Int(readU32(fileData, 8))
        let compressed = fileData.dropFirst(12)
        let payload = try zlibDecompress(Data(compressed), uncompressedSize: uncompSize)
        return (version, payload)
    }

    public static func wrapContainer(magic: String, version: UInt32 = 1003, payload: Data) throws -> Data {
        var out = Data(magic.utf8)
        var ver = version.littleEndian
        var sz = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &ver) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &sz) { out.append(contentsOf: $0) }
        out.append(try zlibCompress(payload))
        return out
    }

    private static func readU32(_ data: Data, _ offset: Int) -> UInt32 {
        let s = data.startIndex + offset
        return UInt32(data[s]) | (UInt32(data[s + 1]) << 8) | (UInt32(data[s + 2]) << 16) | (UInt32(data[s + 3]) << 24)
    }

    private struct Reader {
        let data: Data
        var pos: Int
        init(_ data: Data, offset: Int = 0) { self.data = data; self.pos = data.startIndex + offset }
        var remaining: Int { data.endIndex - pos }
        mutating func u8() throws -> UInt8 {
            guard remaining >= 1 else { throw Failure.truncatedData }
            let b = data[pos]; pos += 1; return b
        }
        mutating func u32() throws -> UInt32 {
            guard remaining >= 4 else { throw Failure.truncatedData }
            let v = UInt32(data[pos]) | (UInt32(data[pos + 1]) << 8) | (UInt32(data[pos + 2]) << 16) | (UInt32(data[pos + 3]) << 24)
            pos += 4
            return v
        }
        mutating func bytes(_ count: Int) throws -> Data {
            guard count >= 0, remaining >= count else { throw Failure.truncatedData }
            let sub = Data(data[pos ..< pos + count])
            pos += count
            return sub
        }
        mutating func lenBytes() throws -> Data {
            try bytes(Int(try u32()))
        }
        mutating func lenString(_ encoding: String.Encoding) throws -> String {
            let raw = try lenBytes()
            return String(data: raw, encoding: encoding) ?? String(decoding: raw, as: UTF8.self)
        }
    }

    private struct Writer {
        var data = Data()
        mutating func u8(_ v: UInt8) { data.append(v) }
        mutating func u32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        mutating func f32(_ v: Double) {
            u32(Float(v).bitPattern)
        }
        mutating func lenBytes(_ raw: Data) {
            u32(UInt32(raw.count))
            data.append(raw)
        }
        mutating func lenString(_ s: String, encoding: String.Encoding) {
            lenBytes(s.data(using: encoding) ?? Data(s.utf8))
        }
    }
}
