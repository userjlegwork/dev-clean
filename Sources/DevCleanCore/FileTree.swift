import Foundation

/// Walks folders with `fts`, which reads names, types, sizes and dates straight from the kernel.
/// `FileManager.enumerator` builds a URL and a set of resource values per file, which adds up over
/// the million-odd files of a dev home folder.
enum FileTree {
    struct Entry {
        fileprivate let node: UnsafeMutablePointer<FTSENT>
        private var info: stat { node.pointee.fts_statp.pointee }

        var path: String { String(cString: node.pointee.fts_path) }
        var name: String { (path as NSString).lastPathComponent }
        /// 0 for the folder the walk started at.
        var level: Int { Int(node.pointee.fts_level) }
        /// Like `du`: blocks really used, so sparse files count what they take.
        var allocatedSize: UInt64 { UInt64(max(info.st_blocks, 0)) * 512 }
        var modified: Date {
            #if canImport(Darwin)
            let time = info.st_mtimespec
            #else
            let time = info.st_mtim
            #endif
            return Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1_000_000_000)
        }
        var isRegularFile: Bool { info.st_mode & S_IFMT == S_IFREG }
    }

    /// Visits `root` and everything under it. Symlinks are never followed. Folders for which `enter`
    /// returns false are skipped; unreadable ones are too.
    static func walk(_ root: String, enter: (Entry) -> Bool = { _ in true }, visit: (Entry) -> Void) {
        guard let start = strdup(root) else { return }
        defer { free(start) }
        var roots: [UnsafeMutablePointer<CChar>?] = [start, nil]
        // NOCHDIR: the working directory belongs to the whole process, not this thread.
        guard let stream = fts_open(&roots, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return }
        defer { fts_close(stream) }

        while let node = fts_read(stream) {
            let entry = Entry(node: node)
            switch Int32(node.pointee.fts_info) {
            case FTS_D:
                if enter(entry) { visit(entry) } else { _ = fts_set(stream, node, FTS_SKIP) }
            case FTS_F, FTS_DEFAULT:
                visit(entry)
            default:
                break // second visit to a folder, symlinks, errors
            }
        }
    }
}

/// Runs slow file walks at a priority that stays low. A `Task`'s priority doesn't: when the main actor
/// awaits it, Swift raises it to match, and the walk ends up competing with your builds.
public enum LowPriority {
    public enum Level: Sendable {
        /// Someone pressed a button and is watching.
        case waiting
        /// Nobody asked: efficiency cores only on Apple silicon, and disk access gives way to other apps.
        case background

        var qos: DispatchQoS { self == .waiting ? .utility : .background }
        /// How many folders to size at once.
        public var width: Int { self == .waiting ? 2 : 1 }
    }

    public static func run<T: Sendable>(_ level: Level, _ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: level.qos.qosClass).async(qos: level.qos, flags: .enforceQoS) {
                continuation.resume(returning: work())
            }
        }
    }
}
