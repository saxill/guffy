import Foundation

/// Why a file can't be read, in words for the person who double-clicked it.
public struct FileProblem: Error, Equatable, CustomStringConvertible {
    public let message: String
    public var description: String { message }
    init(_ message: String) { self.message = message }
}

/// One entry of the file's description.
public struct Field: Sendable {
    public let key: String
    public let value: Value
}

public indirect enum Value: Sendable {
    case unsigned(UInt64)
    case signed(Int64)
    case number(Double)
    case flag(Bool)
    /// `length` is the size in the file. Very long texts are cut to `GGUFFile.Limits.keptText`.
    case text(String, length: UInt64)
    /// Long lists keep only their first entries.
    case list(type: String, count: UInt64, first: [Value])

    public var typeName: String {
        switch self {
        case .unsigned: return "whole number"
        case .signed: return "whole number"
        case .number: return "number"
        case .flag: return "yes/no"
        case .text: return "text"
        case .list(let type, _, _): return "list of \(type)"
        }
    }

    public var whole: UInt64? {
        switch self {
        case .unsigned(let n): return n
        case .signed(let n): return n >= 0 ? UInt64(n) : nil
        case .flag(let on): return on ? 1 : 0
        default: return nil
        }
    }

    public var string: String? {
        if case .text(let s, _) = self { return s }
        return nil
    }
}

public struct Tensor: Sendable {
    public let name: String
    public let shape: [UInt64]
    public let typeID: UInt32
    public let offset: UInt64
    public let elements: UInt64
    /// Unknown when the file uses a number format this version doesn't know.
    public let bytes: UInt64?

    public var typeName: String { TensorType.find(typeID)?.name ?? "type \(typeID)" }
}

/// The description at the start of a `.gguf` file.
///
/// These files come from strangers. Every length, count and offset is compared with what is
/// really in the file before it is used, sums are checked for overflow, nothing is allocated
/// from a number in the file, and reading stops at `Limits`. Nothing in the file is run.
public struct GGUFFile: Sendable {
    public enum Limits {
        static let header: UInt64 = 256 << 20     // the largest tokenizers need about 20 MB
        static let fields: UInt64 = 65_536
        static let tensors: UInt64 = 262_144
        static let keyLength: UInt64 = 65_535     // from the GGUF specification
        static let tensorName: UInt64 = 1_024
        static let keptText = 262_144
        static let keptList = 1_024
        static let keptListText = 256
    }

    public let path: String
    public let fileSize: UInt64
    public let version: UInt32
    public let fields: [Field]
    public let tensors: [Tensor]
    /// Where the tensor data starts.
    public let dataStart: UInt64
    /// How long the file has to be to hold every tensor it lists.
    public let expectedSize: UInt64

    public var isComplete: Bool { fileSize >= expectedSize }

    public subscript(key: String) -> Value? { index[key] }
    private let index: [String: Value]

    public init(path: String) throws {
        var reader = try ByteReader(path: path)
        defer { reader.close() }
        self.path = path
        fileSize = reader.size

        try Self.checkMagic(&reader)
        version = try reader.u32()
        if version == 1 {
            throw FileProblem("This file uses the first version of GGUF from 2023, which llama.cpp no longer reads.")
        }
        if version.byteSwapped >= 1 && version.byteSwapped <= 3 {
            throw FileProblem("This file is written for big-endian computers. It won't run on a Mac.")
        }
        guard version == 2 || version == 3 else {
            throw FileProblem("This file says it is GGUF version \(version). This app knows versions 2 and 3.")
        }

        let tensorCount = try reader.u64()
        let fieldCount = try reader.u64()
        // The shortest possible entry is 13 bytes for a field and 24 for a tensor.
        guard fieldCount <= Limits.fields, fieldCount <= reader.remaining / 13 else {
            throw FileProblem("The file claims \(fieldCount) description fields, which can't be right. It is damaged or not a real model.")
        }
        guard tensorCount <= Limits.tensors, tensorCount <= reader.remaining / 24 else {
            throw FileProblem("The file claims \(tensorCount) tensors, which can't be right. It is damaged or cut short.")
        }

        var fields: [Field] = []
        var index: [String: Value] = [:]
        for _ in 0..<fieldCount {
            let key = try reader.text(max: Limits.keyLength, keep: 256).0
            let value = try Self.readValue(&reader, type: try reader.u32(), insideList: false)
            guard index[key] == nil else {
                throw FileProblem("The file lists “\(key.shown)” twice. It is damaged or made to mislead.")
            }
            index[key] = value
            fields.append(Field(key: key, value: value))
        }

        let alignment = index["general.alignment"]?.whole ?? 32
        guard alignment >= 1, alignment <= 1 << 20, alignment & (alignment - 1) == 0 else {
            throw FileProblem("The file asks for an impossible data layout (\(alignment)). It is damaged.")
        }

        var tensors: [Tensor] = []
        var names = Set<String>()
        for _ in 0..<tensorCount {
            let name = try reader.text(max: Limits.tensorName, keep: 1_024).0
            guard names.insert(name).inserted else {
                throw FileProblem("The file lists the tensor “\(name.shown)” twice. It is damaged.")
            }
            let dimensions = try reader.u32()
            guard dimensions <= 4 else {
                throw FileProblem("The tensor “\(name.shown)” has \(dimensions) dimensions. A model has at most 4.")
            }
            var shape: [UInt64] = []
            var elements: UInt64 = 1
            for _ in 0..<dimensions {
                let size = try reader.u64()
                let (product, overflow) = elements.multipliedReportingOverflow(by: size)
                guard !overflow, product <= UInt64(Int64.max) else {
                    throw FileProblem("The tensor “\(name.shown)” claims an impossible size. The file is damaged.")
                }
                elements = product
                shape.append(size)
            }
            let typeID = try reader.u32()
            let offset = try reader.u64()
            guard offset % alignment == 0 else {
                throw FileProblem("The tensor “\(name.shown)” starts in the wrong place. The file is damaged.")
            }
            var bytes: UInt64?
            if let type = TensorType.find(typeID) {
                guard (shape.first ?? 1) % type.block == 0 else {
                    throw FileProblem("The tensor “\(name.shown)” doesn't match its number format. The file is damaged.")
                }
                let (size, overflow) = (elements / type.block).multipliedReportingOverflow(by: type.bytes)
                guard !overflow else {
                    throw FileProblem("The tensor “\(name.shown)” claims an impossible size. The file is damaged.")
                }
                bytes = size
            }
            tensors.append(Tensor(name: name, shape: shape, typeID: typeID, offset: offset, elements: elements, bytes: bytes))
        }

        // `position` is at most the header limit, so this can't overflow.
        let start = (reader.position + alignment - 1) / alignment * alignment
        var end = tensors.isEmpty ? reader.position : start
        for tensor in tensors {
            let (from, overflow1) = start.addingReportingOverflow(tensor.offset)
            let (to, overflow2) = from.addingReportingOverflow(tensor.bytes ?? 0)
            guard !overflow1, !overflow2 else {
                throw FileProblem("The tensor “\(tensor.name.shown)” points far outside the file. The file is damaged.")
            }
            end = max(end, to)
        }

        self.fields = fields
        self.index = index
        self.tensors = tensors
        dataStart = start
        expectedSize = end
    }

    // MARK: - Pieces

    private static func readValue(_ reader: inout ByteReader, type: UInt32, insideList: Bool) throws -> Value {
        switch type {
        case 0: return .unsigned(UInt64(try reader.u8()))
        case 1: return .signed(Int64(Int8(bitPattern: try reader.u8())))
        case 2: return .unsigned(UInt64(try reader.u16()))
        case 3: return .signed(Int64(Int16(bitPattern: try reader.u16())))
        case 4: return .unsigned(UInt64(try reader.u32()))
        case 5: return .signed(Int64(Int32(bitPattern: try reader.u32())))
        case 6: return .number(Double(Float(bitPattern: try reader.u32())))
        case 7: return .flag(try reader.u8() != 0)
        case 8:
            let keep = insideList ? Limits.keptListText : Limits.keptText
            let (text, length) = try reader.text(max: .max, keep: keep)
            return .text(text, length: length)
        case 9:
            guard !insideList else {
                throw FileProblem("The file has a list inside a list, which GGUF readers don't accept.")
            }
            return try readList(&reader)
        case 10: return .unsigned(try reader.u64())
        case 11: return .signed(Int64(bitPattern: try reader.u64()))
        case 12: return .number(Double(bitPattern: try reader.u64()))
        default:
            throw FileProblem("The description uses an unknown kind of value (\(type)). The file is damaged or newer than this app.")
        }
    }

    private static func readList(_ reader: inout ByteReader) throws -> Value {
        let type = try reader.u32()
        let count = try reader.u64()
        let kinds: [UInt32: (name: String, size: UInt64)] = [
            0: ("numbers", 1), 1: ("numbers", 1), 2: ("numbers", 2), 3: ("numbers", 2),
            4: ("numbers", 4), 5: ("numbers", 4), 6: ("numbers", 4), 7: ("yes/no", 1),
            8: ("texts", 8), 10: ("numbers", 8), 11: ("numbers", 8), 12: ("numbers", 8),
        ]
        guard let kind = kinds[type] else {
            throw FileProblem(type == 9
                ? "The file has a list inside a list, which GGUF readers don't accept."
                : "The description uses an unknown kind of value (\(type)). The file is damaged or newer than this app.")
        }
        // A text takes at least 8 bytes, for its own length.
        guard count <= reader.remaining / kind.size else {
            throw FileProblem("The file claims a list of \(count) entries but ends before that. It is damaged or cut short.")
        }
        var first: [Value] = []
        let kept = min(count, UInt64(Limits.keptList))
        for _ in 0..<kept {
            first.append(try readValue(&reader, type: type, insideList: true))
        }
        if type == 8 {
            for _ in kept..<count { try reader.skip(try reader.u64()) }
        } else {
            try reader.skip((count - kept) * kind.size)
        }
        return .list(type: kind.name, count: count, first: first)
    }

    /// Says what the file really is when it isn't a GGUF, since a failed download often keeps the name.
    private static func checkMagic(_ reader: inout ByteReader) throws {
        guard reader.size > 0 else {
            throw FileProblem("This file is empty. The download probably didn't start.")
        }
        let start = reader.peek(512)
        if start.starts(with: Array("GGUF".utf8)) {
            guard reader.size >= 24 else {
                throw FileProblem("This file stops right after its first bytes. The download was cut short.")
            }
            _ = try reader.u32()
            return
        }
        let text = String(decoding: start, as: UTF8.self).lowercased()
        if text.hasPrefix("version https://git-lfs") {
            throw FileProblem("This is a Git LFS pointer, a small text file that stands in for the model. Run “git lfs pull” in that folder, or download the file itself.")
        }
        if text.contains("<!doctype html") || text.contains("<html") {
            throw FileProblem("This is a web page saved under a model's name. Download the file again, and use the page's download button.")
        }
        if start.allSatisfy({ $0 == 0 }) {
            throw FileProblem("This file starts with nothing but zeros. The download probably didn't finish.")
        }
        if ["ggml", "lmgg", "tjgg", "fmgg", "algg"].contains(where: { text.hasPrefix($0) }) {
            throw FileProblem("This is a GGML file, the older format from before GGUF. llama.cpp no longer reads it.")
        }
        if start.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
            throw FileProblem("This is a zip archive or a PyTorch model, not a GGUF file.")
        }
        throw FileProblem("This isn't a GGUF file. It has the name, but not the contents.")
    }
}

// MARK: - Reading bytes

/// Reads forward through a file and never past its end or the header limit.
struct ByteReader {
    let size: UInt64
    private(set) var position: UInt64 = 0
    private let descriptor: Int32
    private var buffer: [UInt8] = []
    private var bufferStart: UInt64 = 0

    private static let endsEarly = "The file ends in the middle of its own description. The download was cut short."

    init(path: String) throws {
        // O_NONBLOCK: a pipe with a .gguf name must not hang the app.
        descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw FileProblem(errno == ENOENT
                ? "The file isn't there any more."
                : "macOS didn't let Guffy read this file (\(String(cString: strerror(errno)))).")
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0 else {
            _ = Foundation.close(descriptor)
            throw FileProblem("This is a folder or a device, not a file.")
        }
        size = UInt64(info.st_size)
    }

    func close() { _ = Foundation.close(descriptor) }

    /// What can still be read: up to the end of the file or the header limit, whichever is nearer.
    var remaining: UInt64 { min(size, GGUFFile.Limits.header) - position }

    mutating func peek(_ count: Int) -> [UInt8] {
        let wanted = Int(min(UInt64(count), remaining))
        guard fill(wanted) else { return [] }
        let from = Int(position - bufferStart)
        return Array(buffer[from..<from + wanted])
    }

    mutating func skip(_ count: UInt64) throws {
        try need(count)
        position += count
    }

    mutating func u8() throws -> UInt8 { try integer() }
    mutating func u16() throws -> UInt16 { try integer() }
    mutating func u32() throws -> UInt32 { try integer() }
    mutating func u64() throws -> UInt64 { try integer() }

    /// The text, cut to `keep` bytes, and its full length in the file.
    mutating func text(max: UInt64, keep: Int) throws -> (String, UInt64) {
        let length = try u64()
        guard length <= max else {
            throw FileProblem("The file has a name of \(length) characters, which can't be right. It is damaged.")
        }
        try need(length)
        let kept = Int(min(length, UInt64(keep)))
        guard fill(kept) else { throw FileProblem(Self.endsEarly) }
        let from = Int(position - bufferStart)
        let text = String(decoding: buffer[from..<from + kept], as: UTF8.self)
        position += length
        return (text, length)
    }

    private mutating func integer<T: FixedWidthInteger>() throws -> T {
        let width = MemoryLayout<T>.size
        try need(UInt64(width))
        guard fill(width) else { throw FileProblem(Self.endsEarly) }
        let from = Int(position - bufferStart)
        var value: T = 0
        for i in 0..<width { value |= T(truncatingIfNeeded: buffer[from + i]) << T(8 * i) }
        position += UInt64(width)
        return value
    }

    private func need(_ count: UInt64) throws {
        guard count <= remaining else {
            if size > GGUFFile.Limits.header, count <= size - position {
                throw FileProblem("The file's description is larger than 256 MB. No real model needs that, so Guffy stopped reading.")
            }
            throw FileProblem(Self.endsEarly)
        }
    }

    /// Makes `count` bytes at `position` available in `buffer`. The caller has checked `remaining`.
    private mutating func fill(_ count: Int) -> Bool {
        if position >= bufferStart, position - bufferStart + UInt64(count) <= UInt64(buffer.count) { return true }
        let wanted = Int(min(UInt64(Swift.max(count, 1 << 18)), size - position))
        var fresh = [UInt8](repeating: 0, count: wanted)
        var got = 0
        while got < wanted {
            let n = fresh.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress! + got, wanted - got, off_t(position) + off_t(got)) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            got += n
        }
        buffer = Array(fresh[..<got])
        bufferStart = position
        return got >= count
    }
}

extension String {
    /// Safe to show: hidden and direction-changing characters are written out, so a file can't
    /// make its name or license read as something else.
    public var shown: String { cleaned(keepingLines: false) }
    public var shownWithLines: String { cleaned(keepingLines: true) }

    private func cleaned(keepingLines: Bool) -> String {
        var out = String.UnicodeScalarView()
        for c in unicodeScalars {
            if keepingLines && (c == "\n" || c == "\t") { out.append(c); continue }
            switch c.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse:
                // The joiner inside family emoji is harmless and common.
                if c.value == 0x200D { out.append(c) } else {
                    out.append(contentsOf: "‹\(String(c.value, radix: 16, uppercase: true))›".unicodeScalars)
                }
            default: out.append(c)
            }
        }
        return String(out)
    }
}
