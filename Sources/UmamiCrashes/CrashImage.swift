import Foundation
import MachO

/// The binary the app's code lives in: where its `__TEXT` segment is loaded
/// and its UUID, which names the dSYM that turns offsets into function names.
package struct CrashImage: Equatable {
    package let start: UInt
    package let end: UInt
    package let uuid: String

    package init(start: UInt, end: UInt, uuid: String) {
        self.start = start
        self.end = end
        self.uuid = uuid
    }

    package func contains(_ address: UInt) -> Bool { address >= start && address < end }

    /// Reads the Mach-O header at `header`, for example `#dsohandle`. Umami is
    /// linked into the app binary, so its own image is the app's. Handles the
    /// 32-bit header too, which arm64_32 watch apps use.
    package static func containing(_ header: UnsafeRawPointer) -> CrashImage? {
        let magic = header.load(as: UInt32.self)
        let is64 = magic == MH_MAGIC_64
        guard is64 || magic == MH_MAGIC else { return nil }
        let ncmds = is64 ? header.load(as: mach_header_64.self).ncmds : header.load(as: mach_header.self).ncmds
        var command = header + (is64 ? MemoryLayout<mach_header_64>.size : MemoryLayout<mach_header>.size)
        var textSize: UInt?
        var uuid: UUID?
        for _ in 0..<ncmds {
            let load = command.load(as: load_command.self)
            switch load.cmd {
            case UInt32(LC_SEGMENT_64):
                let segment = command.load(as: segment_command_64.self)
                if name(segment.segname) == SEG_TEXT { textSize = UInt(segment.vmsize) }
            case UInt32(LC_SEGMENT):
                let segment = command.load(as: segment_command.self)
                if name(segment.segname) == SEG_TEXT { textSize = UInt(segment.vmsize) }
            case UInt32(LC_UUID):
                uuid = UUID(uuid: command.load(as: uuid_command.self).uuid)
            default:
                break
            }
            command += Int(load.cmdsize)
        }
        guard let textSize, let uuid else { return nil }
        let start = UInt(bitPattern: header)
        return CrashImage(start: start, end: start + textSize, uuid: uuid.uuidString)
    }

    private static func name<T>(_ segname: T) -> String {
        withUnsafeBytes(of: segname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
