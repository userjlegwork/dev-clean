import Foundation

public enum DirectorySizer {
    /// Allocated bytes under `path`, like `du`. Symlinks aren't followed. Counts APFS clones at full size,
    /// so it can overstate what deleting would free.
    /// Folders whose name `skip` returns true for aren't entered.
    public static func allocatedSize(of path: String, skip: (String) -> Bool = { _ in false }) -> UInt64 {
        var total: UInt64 = 0
        FileTree.walk(path, enter: { $0.level == 0 || !skip($0.name) }) { entry in
            if entry.isRegularFile { total += entry.allocatedSize }
        }
        return total
    }
}
