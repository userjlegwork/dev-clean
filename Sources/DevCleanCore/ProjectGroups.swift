import Foundation

/// Groups "Top memory" so dev processes show up under the project they work for ("~/projects/shop · Django,
/// Celery") instead of one "python3.14" row that mixes every project.
public struct ProjectGrouper {
    /// Scripts run by these belong to the folder they run in. Everything else keeps its own name.
    static let interpreters = DevServerScanner.candidatePrefixes.filter { $0 != "postgres" }
    /// Coding agents run inside a project folder too, but stopping that project shouldn't end your session,
    /// so they and what they start (MCP servers) get their own row.
    static let agents: Set<String> = ["claude", "codex", "gemini", "opencode"]

    private enum Owner: Equatable {
        case project(String)
        case agent(String)
    }

    private let rules: DevServerRules
    private let home: String
    private let arguments: (Int32) -> [String]?
    private let workingDirectory: (Int32) -> String?
    private let gitRoot: (String) -> String?

    public init(rules: DevServerRules, home: String = NSHomeDirectory(),
                arguments: @escaping (Int32) -> [String]? = { ProcessScanner.arguments(pid: $0) },
                workingDirectory: @escaping (Int32) -> String? = { ProcessScanner.workingDirectory(pid: $0) },
                gitRoot: @escaping (String) -> String? = { DevServerScanner.gitRoot(from: $0) }) {
        self.rules = rules
        self.home = home
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.gitRoot = gitRoot
    }

    /// Largest first. Apps are grouped as in `ProcessScanner.group`; Postgres stays under its own name.
    public func group(_ samples: [ProcessSample], projects: [DevServerProject]) -> [AppGroup] {
        let byPID = Dictionary(samples.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var owners: [Int32: Owner] = [:]
        for project in projects {
            for instance in project.instances where instance.kind != .postgres {
                for target in instance.stopTargets { owners[target.pid] = .project(project.root) }
            }
        }
        for sample in samples where owners[sample.pid] == nil && Self.isTool(sample) {
            if let agent = agentName(sample) { owners[sample.pid] = .agent(agent) }
        }

        let known = owners
        var others: [ProcessSample] = []
        var members: [String: [ProcessSample]] = [:]
        var agentMembers: [String: [ProcessSample]] = [:]
        for sample in samples {
            switch Self.isTool(sample) ? owner(of: sample, known: known, byPID: byPID) : nil {
            case .project(let root)?: members[root, default: []].append(sample)
            case .agent(let name)?: agentMembers[name, default: []].append(sample)
            case nil: others.append(sample)
            }
        }

        var groups = ProcessScanner.group(others)
        for (name, samples) in agentMembers {
            let bytes = samples.reduce(0) { $0 + $1.footprint }
            // The tool's own app or binary may already have a row under the same name.
            if let index = groups.firstIndex(where: { $0.name == name }) {
                groups[index].footprint += bytes
                groups[index].pids += samples.map(\.pid)
            } else {
                groups.append(AppGroup(name: name, footprint: bytes, pids: samples.map(\.pid)))
            }
        }
        let byRoot = Dictionary(projects.map { ($0.root, $0) }, uniquingKeysWith: { first, _ in first })
        for (root, samples) in members {
            let project = byRoot[root]
            groups.append(AppGroup(
                name: (project ?? DevServerProject(root: root, servers: [])).displayName(home: home),
                footprint: samples.reduce(0) { $0 + $1.footprint },
                pids: samples.map(\.pid),
                projectRoot: root,
                contents: Self.contents(samples, project: project),
                isProtected: project?.isProtected == true || rules.isProtected([root])))
        }
        return groups.sorted { ($1.footprint, $0.name) < ($0.footprint, $1.name) }
    }

    /// The nearest known ancestor decides (a Celery pool worker, an agent's MCP server); otherwise the folder
    /// an interpreter runs in.
    private func owner(of sample: ProcessSample, known: [Int32: Owner], byPID: [Int32: ProcessSample]) -> Owner? {
        var current: ProcessSample? = sample
        var seen: Set<Int32> = []
        while let candidate = current, candidate.pid > 1, seen.insert(candidate.pid).inserted {
            if let owner = known[candidate.pid] { return owner }
            current = candidate.parentPID.flatMap { byPID[$0] }
        }
        let name = sample.name.lowercased()
        guard Self.interpreters.contains(where: name.hasPrefix), let folder = workingDirectory(sample.pid) else { return nil }
        let root = gitRoot(folder) ?? folder
        // Tools started from nowhere in particular, or from an app's own data folder, aren't a project.
        guard root != "/", root != home, !root.hasPrefix(home + "/Library/") else { return nil }
        return .project(root)
    }

    /// Outside any app bundle and not part of macOS. Homebrew's Python runs from a "Python.app" but is a tool.
    private static func isTool(_ sample: ProcessSample) -> Bool {
        guard let path = sample.executablePath, !StopPlanner.isSystem(path), sample.name != "postgres" else { return false }
        return !path.contains(".app/") || sample.appName == "Python"
    }

    /// "claude" run directly, or `node …/bin/codex`.
    private func agentName(_ sample: ProcessSample) -> String? {
        if Self.agents.contains(sample.name) { return sample.name }
        return (arguments(sample.pid) ?? []).prefix(2).lazy
            .map { ($0 as NSString).lastPathComponent }
            .first(where: Self.agents.contains)
    }

    /// "Django, Celery" for recognized servers, otherwise what's running ("python3.14, node").
    private static func contents(_ samples: [ProcessSample], project: DevServerProject?) -> String {
        let kinds = Set((project?.instances ?? []).map(\.kind))
        let names = kinds.isEmpty
            ? Set(samples.map(\.name)).sorted()
            : DevServerKind.allCases.filter(kinds.contains).map(\.rawValue)
        return names.prefix(3).joined(separator: ", ")
    }
}
