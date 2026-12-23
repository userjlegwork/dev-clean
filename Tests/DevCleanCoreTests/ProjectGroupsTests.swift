import Foundation
import Testing
@testable import DevCleanCore

private let python = "/Users/me/.local/share/uv/python/bin/python3.14"

private func sample(_ pid: Int32, _ path: String, parent: Int32 = 1, bytes: UInt64 = 100) -> ProcessSample {
    ProcessSample(pid: pid, name: (path as NSString).lastPathComponent, executablePath: path, footprint: bytes,
                  startTime: nil, parentPID: parent)
}

private func server(_ process: ProcessSample, _ kind: DevServerKind, root: String, protected: Bool = false) -> DevServer {
    DevServer(process: process, kind: kind, arguments: [], workingDirectory: root, port: nil, projectRoot: root,
              isProtected: protected, instanceID: process.pid)
}

@Suite struct ProjectGrouperTests {
    /// Every `/Users/me/code/<name>` is a git checkout.
    private func group(_ samples: [ProcessSample], projects: [DevServerProject] = [], protected: [String] = [],
                       folders: [Int32: String] = [:], arguments: [Int32: [String]] = [:]) -> [AppGroup] {
        ProjectGrouper(rules: DevServerRules(protectedPaths: protected), home: "/Users/me",
                       arguments: { arguments[$0] }, workingDirectory: { folders[$0] },
                       gitRoot: { folder in
                           let parts = folder.split(separator: "/")
                           return parts.count >= 4 && parts[2] == "code" ? "/" + parts.prefix(4).joined(separator: "/") : nil
                       }).group(samples, projects: projects)
    }

    @Test func splitsOneInterpreterByProject() {
        let django = sample(10, python, bytes: 300), celery = sample(11, python), other = sample(20, python)
        let shop = DevServerProject(root: "/Users/me/code/shop", servers: [
            server(django, .django, root: "/Users/me/code/shop"), server(celery, .celery, root: "/Users/me/code/shop"),
        ])
        // 12 is a Celery pool worker: not recognized itself, found through its parent.
        let groups = group([django, celery, sample(12, python, parent: 11), other], projects: [shop],
                           folders: [20: "/Users/me/code/blog/scripts"])
        #expect(groups.map(\.name) == ["/Users/me/code/shop", "/Users/me/code/blog"]
            .map { DevServerProject(root: $0, servers: []).displayName(home: "/Users/me") })
        #expect(groups[0].pids == [10, 11, 12] && groups[0].footprint == 500)
        #expect(groups[0].contents == "Django, Celery")
        #expect(groups[1].contents == "python3.14")
    }

    @Test func appsAndOtherToolsKeepTheirName() {
        let groups = group([
            sample(1, "/Applications/Slack.app/Contents/MacOS/Slack", bytes: 400),
            sample(2, "/Applications/Codex.app/Contents/Resources/node", bytes: 300),
            sample(3, "/opt/homebrew/bin/redis-server", bytes: 200),
            sample(4, python),
        ], folders: [2: "/Users/me/code/shop", 3: "/Users/me/code/shop", 4: "/Users/me"])
        #expect(groups.map(\.name) == ["Slack", "Codex", "redis-server", "python3.14"])
        #expect(groups.allSatisfy { $0.projectRoot == nil })
    }

    @Test func homebrewPythonCountsAsATool() {
        let path = "/opt/homebrew/Cellar/python@3.14/3.14.0/Frameworks/Python.framework/Versions/3.14/Resources/Python.app/Contents/MacOS/Python"
        #expect(group([sample(1, path)], folders: [1: "/Users/me/code/shop"]).first?.projectRoot == "/Users/me/code/shop")
    }

    @Test func postgresKeepsItsOwnRow() {
        let main = sample(1, "/opt/homebrew/bin/postgres")
        let project = DevServerProject(root: "/opt/homebrew/var/postgres", servers: [server(main, .postgres, root: "/opt/homebrew/var/postgres")])
        #expect(group([main], projects: [project]).map(\.name) == ["postgres"])
    }

    /// Stopping a project must not end the agent session working in it, but servers the agent started count.
    @Test func codingAgentsStayOutOfTheProject() {
        let node = "/opt/homebrew/bin/node"
        let vite = sample(12, node, parent: 10)
        let shop = DevServerProject(root: "/Users/me/code/shop", servers: [server(vite, .vite, root: "/Users/me/code/shop")])
        let groups = group([sample(10, node), sample(11, node, parent: 10, bytes: 50), vite], projects: [shop],
                           folders: [10: "/Users/me/code/shop", 11: "/Users/me/code/shop", 12: "/Users/me/code/shop"],
                           arguments: [10: ["node", "/opt/homebrew/bin/codex"]])
        #expect(groups.first { $0.name == "codex" }?.pids == [10, 11])
        #expect(groups.first { $0.projectRoot != nil }?.pids == [12])
    }

    @Test func projectsInProtectedFoldersAreMarked() {
        let folders: [Int32: String] = [1: "/Users/me/code/shop", 2: "/Users/me/code/blog"]
        let groups = group([sample(1, python), sample(2, python)], protected: ["/Users/me/code/shop"], folders: folders)
        #expect(groups.filter(\.isProtected).map(\.projectRoot) == ["/Users/me/code/shop"])
    }
}
