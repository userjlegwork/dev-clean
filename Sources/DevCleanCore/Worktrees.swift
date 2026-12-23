import Foundation

/// A linked git worktree (never the main checkout).
public struct Worktree: Sendable, Identifiable, Equatable {
    public var path: String
    /// The main checkout that owns it.
    public var repository: String
    public var head: String?
    /// Short branch name, nil when detached.
    public var branch: String?
    public var isLocked: Bool
    /// Folder is gone; only git's bookkeeping is left.
    public var isPrunable: Bool
    /// A Codex folder (~/.codex/worktrees/<id>) that no repository lists as a worktree any more:
    /// git forgot it but the files stayed. `path` is the <id> folder itself.
    public var isOrphan = false
    /// For an orphan, the names of what's inside the <id> folder.
    public var contents: [String] = []

    public var id: String { path }

    /// "5e1e · acubliss" for Codex worktrees, otherwise the path with ~ and /tmp shortened.
    public func displayName(home: String = NSHomeDirectory()) -> String {
        let path = DevServerRules.normalize(path)
        let codex = home + "/.codex/worktrees/"
        if path.hasPrefix(codex) {
            let parts = path.dropFirst(codex.count).split(separator: "/")
            if parts.count == 2 { return "\(parts[0]) · \(parts[1])" }
            if parts.count == 1, isOrphan {
                return contents.isEmpty ? "\(parts[0]) · empty" : "\(parts[0]) · \(contents.joined(separator: ", "))"
            }
        }
        return (path as NSString).abbreviatingWithTildeInPath
    }
}

/// What makes removal unsafe, read right before acting.
public struct WorktreeStatus: Sendable, Equatable {
    public var changedFiles: Int
    public var unpushedCommits: Int
    /// Last sign of someone working here: a commit or checkout, git reading it, or a file changing.
    public var lastActivity: Date?
    /// Processes whose working directory or executable is inside the worktree.
    public var processes: [RunningProcess]
    /// git couldn't read it; treat as unsafe.
    public var error: String?

    public init(changedFiles: Int = 0, unpushedCommits: Int = 0, lastActivity: Date? = nil,
                processes: [RunningProcess] = [], error: String? = nil) {
        self.changedFiles = changedFiles
        self.unpushedCommits = unpushedCommits
        self.lastActivity = lastActivity
        self.processes = processes
        self.error = error
    }

    /// Reasons not to remove. Empty means `git worktree remove` (without --force) can go ahead.
    public func blockers(for worktree: Worktree, protectedPaths: [String] = [], now: Date = Date()) -> [String] {
        var reasons: [String] = []
        if let error { reasons.append(error) }
        // An orphan's changes can't be checked with git, so recent files mean someone may still be at work.
        if worktree.isOrphan, let lastActivity, now.timeIntervalSince(lastActivity) < Worktrees.orphanGracePeriod {
            reasons.append("Changed in the last day")
        }
        if worktree.isLocked { reasons.append("Locked") }
        if DevServerRules(protectedPaths: protectedPaths).isProtected([worktree.path]) { reasons.append("In a protected folder") }
        if changedFiles > 0 { reasons.append("\(changedFiles) uncommitted change\(changedFiles == 1 ? "" : "s")") }
        if unpushedCommits > 0 { reasons.append("\(unpushedCommits) commit\(unpushedCommits == 1 ? "" : "s") not on any remote") }
        if !processes.isEmpty { reasons.append("In use by \(processNames.prefix(3).joined(separator: ", "))") }
        return reasons
    }

    /// Distinct names of the processes inside, in order.
    public var processNames: [String] {
        var seen = Set<String>()
        return processes.map(\.name).filter { seen.insert($0).inserted }
    }
}

public enum Worktrees {
    static let git = "/usr/bin/git"

    // MARK: - Discovery

    /// Main checkouts that own Codex worktrees (~/.codex/worktrees/<id>/<repo>), plus any extra repositories.
    public static func repositories(home: String = NSHomeDirectory(), extra: [String] = []) -> [String] {
        let codex = home + "/.codex/worktrees"
        var found: [String] = []
        let fm = FileManager.default
        for id in (try? fm.contentsOfDirectory(atPath: codex)) ?? [] {
            for name in (try? fm.contentsOfDirectory(atPath: "\(codex)/\(id)")) ?? [] where !name.hasPrefix(".") {
                if let contents = try? String(contentsOfFile: "\(codex)/\(id)/\(name)/.git", encoding: .utf8),
                   let repository = repository(fromGitFile: contents) {
                    found.append(repository)
                }
            }
        }
        var seen = Set<String>()
        return (found + extra.map { ($0 as NSString).expandingTildeInPath })
            .map(DevServerRules.normalize)
            .filter { seen.insert($0).inserted }
    }

    /// "gitdir: /repo/.git/worktrees/name" → "/repo".
    static func repository(fromGitFile contents: String) -> String? {
        guard let line = contents.split(whereSeparator: \.isNewline).first, line.hasPrefix("gitdir: "),
              let range = line.range(of: "/.git/worktrees/") else { return nil }
        return String(line[line.index(line.startIndex, offsetBy: "gitdir: ".count)..<range.lowerBound])
    }

    // MARK: - Orphans

    /// Orphans whose files changed more recently than this are left alone.
    public static let orphanGracePeriod: TimeInterval = 24 * 3_600

    /// Folders under ~/.codex/worktrees that aren't a worktree any repository lists (`registered`).
    /// A checkout whose `.git` file still points at an existing worktree record counts as registered
    /// even if listing failed, so a broken repository never turns its worktrees into orphans.
    public static func orphans(home: String = NSHomeDirectory(), registered: Set<String>) -> [Worktree] {
        let codex = home + "/.codex/worktrees"
        let fm = FileManager.default
        let registered = Set(registered.map(DevServerRules.normalize))
        var orphans: [Worktree] = []
        for id in ((try? fm.contentsOfDirectory(atPath: codex)) ?? []).sorted() where !id.hasPrefix(".") {
            let folder = "\(codex)/\(id)"
            guard isRealDirectory(folder) else { continue }
            let names = ((try? fm.contentsOfDirectory(atPath: folder)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
            let linked = names.contains { name in
                let path = "\(folder)/\(name)"
                if registered.contains(DevServerRules.normalize(path)) { return true }
                guard let contents = try? String(contentsOfFile: path + "/.git", encoding: .utf8),
                      let line = contents.split(whereSeparator: \.isNewline).first, line.hasPrefix("gitdir: ") else { return false }
                return fm.fileExists(atPath: String(line.dropFirst("gitdir: ".count)))
            }
            guard !linked else { continue }
            orphans.append(Worktree(path: folder, repository: "", isLocked: false, isPrunable: false,
                                    isOrphan: true, contents: names))
        }
        return orphans
    }

    /// Git can't say what changed in an orphan, so its status is the newest file date,
    /// processes inside, and, for any full clone in it (a `.git` folder), uncommitted and unpushed work.
    static func orphanStatus(_ orphan: Worktree, processes: [RunningProcess],
                             level: LowPriority.Level = .waiting) async -> WorktreeStatus {
        var status = WorktreeStatus(processes: processesInside(orphan.path, processes))
        let fm = FileManager.default
        // First: walking offloaded folders would download them.
        guard !orphan.contents.contains(where: { hasOfflineFiles("\(orphan.path)/\($0)") }) else {
            status.error = "Files are offloaded to iCloud, so changes can't be checked"
            return status
        }
        status.lastActivity = await LowPriority.run(level) { newestModification(orphan.path) }
        for name in orphan.contents {
            let path = "\(orphan.path)/\(name)"
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: path + "/.git", isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            let changes = await CommandRunner.run(git, statusCommand(path), timeout: .seconds(30))
            let unpushed = await CommandRunner.run(git, ["-C", path, "rev-list", "--count", "--branches", "--not", "--remotes"],
                                                   timeout: .seconds(30))
            guard changes.status == 0, unpushed.status == 0,
                  let count = Int(unpushed.output.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                status.error = "Couldn't check the git clone in \(name)"
                return status
            }
            status.changedFiles += changes.output.split(whereSeparator: \.isNewline).count
            status.unpushedCommits += count
        }
        return status
    }

    /// Newest modification date of `path` and everything under it. Skips node_modules and .git, whose
    /// dates change on installs and fetches rather than on someone's work.
    static func newestModification(_ path: String) -> Date? {
        var newest: Date?
        FileTree.walk(path, enter: { $0.name != "node_modules" && $0.name != ".git" }) { entry in
            if entry.modified > (newest ?? .distantPast) { newest = entry.modified }
        }
        return newest
    }

    /// A directory, not a symlink to one.
    static func isRealDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// Deletes an orphan outright after re-checking it. Only direct children of ~/.codex/worktrees,
    /// never symlinks: git has nothing left to refuse with, so these checks are the only guard.
    static func deleteOrphan(_ orphan: Worktree, protectedPaths: [String], home: String = NSHomeDirectory()) async -> String? {
        let parent = DevServerRules.normalize(home + "/.codex/worktrees")
        let path = DevServerRules.normalize(orphan.path)
        guard (path as NSString).deletingLastPathComponent == parent, isRealDirectory(path) else {
            return "Not a folder directly inside ~/.codex/worktrees"
        }
        let status = await orphanStatus(orphan, processes: RunningProcess.current())
        let blockers = status.blockers(for: orphan, protectedPaths: protectedPaths)
        guard blockers.isEmpty else { return blockers.joined(separator: "; ") }
        do {
            try FileManager.default.removeItem(atPath: path)
            return nil
        } catch {
            return "Couldn't delete it: \(error.localizedDescription)"
        }
    }

    // MARK: - Listing

    public static func list(repository: String) async -> [Worktree] {
        let output = await CommandRunner.run(git, ["-C", repository, "worktree", "list", "--porcelain"], timeout: .seconds(30))
        guard output.status == 0 else { return [] }
        return parse(output.output, repository: repository)
    }

    /// Parses `git worktree list --porcelain`, dropping the first entry (the main checkout).
    static func parse(_ porcelain: String, repository: String) -> [Worktree] {
        var worktrees: [Worktree] = []
        var current: Worktree?
        for line in porcelain.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("worktree ") {
                if let current { worktrees.append(current) }
                current = Worktree(path: String(line.dropFirst("worktree ".count)), repository: repository,
                                   isLocked: false, isPrunable: false)
            } else if line.hasPrefix("HEAD ") {
                current?.head = String(line.dropFirst("HEAD ".count))
            } else if line.hasPrefix("branch ") {
                let ref = line.dropFirst("branch ".count)
                current?.branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : String(ref)
            } else if line == "locked" || line.hasPrefix("locked ") {
                current?.isLocked = true
            } else if line == "prunable" || line.hasPrefix("prunable ") {
                current?.isPrunable = true
            }
        }
        if let current { worktrees.append(current) }
        return Array(worktrees.dropFirst())
    }

    // MARK: - Status

    /// Reads everything `blockers` needs. `processes` maps a running process label to its cwd and executable.
    public static func status(_ worktree: Worktree, processes: [RunningProcess],
                              level: LowPriority.Level = .waiting) async -> WorktreeStatus {
        if worktree.isOrphan { return await orphanStatus(worktree, processes: processes, level: level) }
        guard !worktree.isPrunable else { return WorktreeStatus() }
        var activity = lastActivity(worktree.path)

        // git status would make iCloud download every offloaded file (and hang meanwhile).
        if hasOfflineFiles(worktree.path) {
            return WorktreeStatus(lastActivity: activity, error: "Files are offloaded to iCloud, so changes can't be checked")
        }
        let edited = await LowPriority.run(level) { newestModification(worktree.path) }
        activity = [activity, edited].compactMap { $0 }.max()

        let changes = await CommandRunner.run(git, statusCommand(worktree.path), timeout: .seconds(30))
        guard changes.status == 0, !changes.timedOut else {
            return WorktreeStatus(lastActivity: activity,
                                  error: changes.timedOut ? "git status timed out" : "git status failed: \(changes.tail)")
        }
        let unpushed = await CommandRunner.run(git, ["-C", worktree.path, "rev-list", "--count", "HEAD", "--not", "--remotes"],
                                               timeout: .seconds(30))
        guard unpushed.status == 0, let count = Int(unpushed.output.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return WorktreeStatus(lastActivity: activity, error: "Couldn't compare with remotes: \(unpushed.tail)")
        }

        return WorktreeStatus(
            changedFiles: changes.output.split(whereSeparator: \.isNewline).count,
            unpushedCommits: count,
            lastActivity: activity,
            processes: processesInside(worktree.path, processes))
    }

    /// `git status` that leaves the index alone: it doesn't hold a lock your own git could trip over, and
    /// doesn't touch the index date that `lastActivity` reads.
    static func statusCommand(_ path: String, _ options: String...) -> [String] {
        ["--no-optional-locks", "-C", path, "status", "--porcelain"] + options
    }

    /// The later of the last reflog entry (checkout, commit, reset) and the index's date, which also moves
    /// when an editor or a shell prompt refreshes git status. The reflog file's own date isn't used:
    /// `git gc` rewrites it.
    static func lastActivity(_ path: String) -> Date? {
        guard let contents = try? String(contentsOfFile: path + "/.git", encoding: .utf8),
              let line = contents.split(whereSeparator: \.isNewline).first, line.hasPrefix("gitdir: ") else { return nil }
        let gitDir = String(line.dropFirst("gitdir: ".count))
        func modified(_ name: String) -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: gitDir + "/" + name))?[.modificationDate] as? Date
        }
        let reflog = (try? String(contentsOfFile: gitDir + "/logs/HEAD", encoding: .utf8))
            .flatMap { $0.split(whereSeparator: \.isNewline).last }
            .flatMap { reflogDate(String($0)) }
        return [reflog ?? modified("HEAD"), modified("index")].compactMap { $0 }.max()
    }

    /// "<old> <new> Name <email> 1793402697 -0300\tcommit: …" → the timestamp.
    static func reflogDate(_ line: String) -> Date? {
        guard let header = line.split(separator: "\t").first, let close = header.lastIndex(of: ">") else { return nil }
        let fields = header[header.index(after: close)...].split(separator: " ")
        return fields.first.flatMap { TimeInterval($0) }.map(Date.init(timeIntervalSince1970:))
    }

    /// True if any top-level file has been offloaded (APFS "dataless": contents live only in iCloud).
    static func hasOfflineFiles(_ path: String) -> Bool {
        let dataless: UInt32 = 0x4000_0000 // SF_DATALESS
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        return entries.prefix(50).contains { name in
            var info = stat()
            return lstat(path + "/" + name, &info) == 0 && info.st_flags & dataless != 0
        }
    }

    static func processesInside(_ path: String, _ processes: [RunningProcess]) -> [RunningProcess] {
        let root = DevServerRules(protectedPaths: [path])
        let me = getpid()
        return processes.filter { $0.pid != me && root.isProtected([$0.workingDirectory, $0.executablePath].compactMap { $0 }) }
    }

    // MARK: - Removal

    /// Re-checks status, then runs `git worktree remove` without --force, so git itself refuses
    /// if anything changed since the check. Ignored files (node_modules, .env) go with it.
    public static func remove(_ worktree: Worktree, protectedPaths: [String]) async -> String? {
        if worktree.isPrunable { return await prune(repository: worktree.repository) }
        if worktree.isOrphan { return await deleteOrphan(worktree, protectedPaths: protectedPaths) }
        let status = await status(worktree, processes: RunningProcess.current())
        let blockers = status.blockers(for: worktree, protectedPaths: protectedPaths)
        guard blockers.isEmpty else { return blockers.joined(separator: "; ") }

        let output = await CommandRunner.run(git, ["-C", worktree.repository, "worktree", "remove", worktree.path],
                                             timeout: .seconds(300))
        return output.status == 0 ? nil : "git refused: \(output.tail)"
    }

    // MARK: - Automatic removal

    /// A worktree must show no activity for this long before automatic cleanup may remove it.
    public static let autoRemoveAfter: TimeInterval = 7 * 86_400

    /// Why automatic cleanup must leave this worktree alone, on top of `blockers`. Nobody is there to notice
    /// a mistake, so anything unknown counts as a reason. Leftover folders and stale records stay manual:
    /// git can't vouch for the first, and the second may be on a disk that isn't plugged in.
    public static func reasonsToKeep(_ worktree: Worktree, status: WorktreeStatus, protectedPaths: [String],
                                     now: Date = Date()) -> [String] {
        guard !worktree.isOrphan, !worktree.isPrunable else { return ["Not a complete worktree"] }
        var reasons = status.blockers(for: worktree, protectedPaths: protectedPaths, now: now)
        if let last = status.lastActivity {
            if now.timeIntervalSince(last) < autoRemoveAfter { reasons.append("Used in the last 7 days") }
        } else {
            reasons.append("Couldn't tell when it was last used")
        }
        return reasons
    }

    /// Removes the worktree if nothing speaks for keeping it, and otherwise returns why it was kept.
    public static func removeIfIdle(_ worktree: Worktree, protectedPaths: [String], now: Date = Date()) async -> [String] {
        // Cheap checks first: most worktrees are kept, and this runs unattended.
        guard !worktree.isOrphan, !worktree.isPrunable else { return ["Not a complete worktree"] }
        if let last = lastActivity(worktree.path), now.timeIntervalSince(last) < autoRemoveAfter {
            return ["Used in the last 7 days"]
        }
        let status = await status(worktree, processes: RunningProcess.current())
        let reasons = await keepReasons(worktree, status: status, protectedPaths: protectedPaths, now: now)
        guard reasons.isEmpty else { return reasons }
        return await remove(worktree, protectedPaths: protectedPaths).map { [$0] } ?? []
    }

    /// `reasonsToKeep`, plus ignored files that would be lost for good.
    public static func keepReasons(_ worktree: Worktree, status: WorktreeStatus, protectedPaths: [String],
                                   now: Date = Date()) async -> [String] {
        let reasons = reasonsToKeep(worktree, status: status, protectedPaths: protectedPaths, now: now)
        guard reasons.isEmpty else { return reasons }
        guard let ignored = await unrecoverableIgnoredFiles(worktree) else { return ["Couldn't list ignored files"] }
        return ignored.isEmpty ? [] : ["Has ignored files that exist nowhere else: \(ignored.prefix(3).joined(separator: ", "))"]
    }

    /// Ignored folders and files that tools make again. Anything else (.env, a local database) might not be.
    static let rebuildableNames: Set<String> = [
        "node_modules", ".venv", "venv", "__pycache__", "dist", "build", ".build", ".next", ".nuxt", ".turbo", ".vite",
        ".cache", ".parcel-cache", ".pytest_cache", ".mypy_cache", ".ruff_cache", ".tox", ".gradle", "DerivedData",
        "coverage", "htmlcov", ".coverage", ".eslintcache", ".DS_Store",
    ]
    static let rebuildableExtensions: Set<String> = ["pyc", "log", "tsbuildinfo", "egg-info"]

    /// Ignored files that `git worktree remove` would delete for good: not rebuildable, and not identical to
    /// the copy in the main checkout (as a copied .env is). Nil if git couldn't list them.
    static func unrecoverableIgnoredFiles(_ worktree: Worktree) async -> [String]? {
        let output = await CommandRunner.run(git, statusCommand(worktree.path, "--ignored", "-z"), timeout: .seconds(30))
        guard output.status == 0, !output.timedOut else { return nil }
        return output.output.split(separator: "\0").compactMap { entry -> String? in
            guard entry.hasPrefix("!! ") else { return nil }
            var path = String(entry.dropFirst(3))
            if path.hasSuffix("/") { path.removeLast() }
            let name = (path as NSString).lastPathComponent
            if rebuildableNames.contains(name) || rebuildableExtensions.contains((name as NSString).pathExtension) { return nil }
            let same = FileManager.default.contentsEqual(atPath: "\(worktree.path)/\(path)", andPath: "\(worktree.repository)/\(path)")
            return same ? nil : path
        }
    }

    // MARK: - Stopping and forcing

    /// Stops whatever is running inside the worktree: SIGTERM, then SIGKILL after `grace`.
    /// Looks the processes up again first, so only what's inside right now is signalled.
    public static func stopProcesses(in worktree: Worktree, protectedPaths: [String],
                                     grace: Duration = .seconds(5)) async -> StopReport? {
        guard !DevServerRules(protectedPaths: protectedPaths).isProtected([worktree.path]) else { return nil }
        let inside = processesInside(worktree.path, RunningProcess.current())
        return await ProcessStopper.stop(inside.map { StopTarget(pid: $0.pid, startTime: $0.startTime) }, grace: grace)
    }

    public struct ForceRemoval: Sendable, Equatable {
        /// Where the folder went, nil if it was already gone.
        public var trashedTo: URL?
        /// Branch created to keep unpushed commits of a detached worktree.
        public var backupBranch: String?
    }

    public enum ForceError: Error, Equatable, CustomStringConvertible {
        case protected
        case inUse([String])
        case failed(String)

        public var description: String {
            switch self {
            case .protected: "In a protected folder"
            case .inUse(let names): "Still in use by \(names.joined(separator: ", ")); stop it first"
            case .failed(let message): message
            }
        }
    }

    /// Removes a worktree git won't remove on its own (uncommitted changes, unpushed commits, locked,
    /// unreadable). Nothing is deleted outright: the folder goes to the Trash with its uncommitted changes,
    /// and unpushed commits on a detached HEAD are kept on a backup branch. Branches stay in the repository.
    public static func forceRemove(_ worktree: Worktree, protectedPaths: [String]) async throws(ForceError) -> ForceRemoval {
        guard !DevServerRules(protectedPaths: protectedPaths).isProtected([worktree.path]) else { throw .protected }
        let inside = processesInside(worktree.path, RunningProcess.current())
        guard inside.isEmpty else { throw .inUse(WorktreeStatus(processes: inside).processNames) }

        var result = ForceRemoval()
        if worktree.branch == nil, let head = worktree.head {
            result.backupBranch = try await backUpDetached(head: head, worktree: worktree)
        }
        if worktree.isLocked {
            let unlock = await CommandRunner.run(git, ["-C", worktree.repository, "worktree", "unlock", worktree.path],
                                                 timeout: .seconds(30))
            guard unlock.status == 0 else { throw .failed("git worktree unlock failed: \(unlock.tail)") }
        }
        if FileManager.default.fileExists(atPath: worktree.path) {
            do {
                var trashed: NSURL?
                try FileManager.default.trashItem(at: URL(fileURLWithPath: worktree.path), resultingItemURL: &trashed)
                result.trashedTo = trashed as URL?
            } catch {
                throw .failed("Couldn't move it to the Trash: \(error.localizedDescription)")
            }
        }
        if !worktree.isOrphan, let error = await prune(repository: worktree.repository) { throw .failed(error) }
        return result
    }

    /// Detached commits not on any remote would only be reachable through the worktree's reflog,
    /// which goes with it. Pins them to "devclean-backup/<short sha>".
    static func backUpDetached(head: String, worktree: Worktree) async throws(ForceError) -> String? {
        let count = await CommandRunner.run(git, ["-C", worktree.repository, "rev-list", "--count", head, "--not", "--remotes"],
                                            timeout: .seconds(30))
        guard count.status == 0, let unpushed = Int(count.output.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw .failed("Couldn't check for unpushed commits: \(count.tail)")
        }
        guard unpushed > 0 else { return nil }
        let name = "devclean-backup/\(head.prefix(7))"
        let branch = await CommandRunner.run(git, ["-C", worktree.repository, "branch", "-f", name, head], timeout: .seconds(30))
        guard branch.status == 0 else { throw .failed("Couldn't save unpushed commits to \(name): \(branch.tail)") }
        return name
    }

    /// Drops bookkeeping for worktrees whose folders are already gone.
    public static func prune(repository: String) async -> String? {
        let output = await CommandRunner.run(git, ["-C", repository, "worktree", "prune"], timeout: .seconds(60))
        return output.status == 0 ? nil : "git worktree prune failed: \(output.tail)"
    }
}

/// A process's name, cwd and executable, for "is anything running in this folder?" checks.
public struct RunningProcess: Sendable, Equatable {
    public var pid: Int32
    public var name: String
    public var workingDirectory: String?
    public var executablePath: String?
    /// Lets a later stop skip a reused PID.
    public var startTime: Date?

    public init(pid: Int32 = 0, name: String, workingDirectory: String?, executablePath: String?, startTime: Date? = nil) {
        self.pid = pid
        self.name = name
        self.workingDirectory = workingDirectory
        self.executablePath = executablePath
        self.startTime = startTime
    }

    public static func current() -> [RunningProcess] {
        ProcessScanner.allPIDs().compactMap { pid in
            guard let name = ProcessScanner.shortName(pid: pid) else { return nil }
            return RunningProcess(pid: pid, name: name, workingDirectory: ProcessScanner.workingDirectory(pid: pid),
                                  executablePath: ProcessScanner.executablePath(pid: pid),
                                  startTime: ProcessScanner.startTime(pid: pid))
        }
    }
}
