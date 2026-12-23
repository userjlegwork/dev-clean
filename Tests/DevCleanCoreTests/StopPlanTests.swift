import Darwin
import Foundation
import Testing
@testable import DevCleanCore

private func sample(_ pid: Int32, _ path: String?, parent: Int32 = 1) -> ProcessSample {
    ProcessSample(pid: pid, name: path.map { ($0 as NSString).lastPathComponent } ?? "unknown", executablePath: path,
                  footprint: 100, startTime: Date(timeIntervalSince1970: 1_000), parentPID: parent)
}

private func project(_ process: ProcessSample, kind: DevServerKind, protected: Bool) -> DevServerProject {
    DevServerProject(root: "/w", servers: [
        DevServer(process: process, kind: kind, arguments: [], workingDirectory: "/w", port: nil, projectRoot: "/w",
                  isProtected: protected, instanceID: process.pid),
    ])
}

@Suite struct StopPlanTests {
    @Test func appQuitsThroughItsMainProcess() {
        let samples = [
            sample(10, "/Applications/Slack.app/Contents/MacOS/Slack"),
            sample(11, "/Applications/Slack.app/Contents/Frameworks/Slack Helper.app/Contents/MacOS/Slack Helper", parent: 10),
        ]
        let plan = StopPlanner(samples: samples, projects: []).plan(for: [10, 11])
        #expect(plan.appPIDs == [10])
        #expect(plan.targets.map(\.pid) == [10, 11])
        #expect(!StopPlanner(samples: samples, projects: []).plan(for: [11]).isApp)
    }

    @Test func commandLineToolsAreSignalled() {
        let plan = StopPlanner(samples: [sample(10, "/usr/local/bin/node")], projects: []).plan(for: [10])
        #expect(!plan.isApp)
        #expect(plan.targets == [StopTarget(pid: 10, startTime: Date(timeIntervalSince1970: 1_000), signal: SIGTERM)])
    }

    @Test(arguments: [
        "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder",
        "/System/Library/Frameworks/WebKit.framework/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent",
        "/usr/libexec/secd",
        "/usr/sbin/cfprefsd",
    ])
    func macOSItselfIsNeverStopped(path: String) {
        #expect(StopPlanner(samples: [sample(10, path)], projects: []).plan(for: [10]) == StopPlan())
    }

    @Test(arguments: [
        "/System/Applications/Mail.app/Contents/MacOS/Mail",
        "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari",
    ])
    func appleAppsCanQuit(path: String) {
        #expect(StopPlanner(samples: [sample(10, path)], projects: []).plan(for: [10]).appPIDs == [10])
    }

    @Test func unknownPathsAndDevCleanItselfAreLeftAlone() {
        let samples = [sample(10, nil), sample(11, "/Users/me/Applications/DevClean.app/Contents/MacOS/DevClean")]
        #expect(StopPlanner(samples: samples, projects: [], ownPID: 11).plan(for: [10, 11, 99]) == StopPlan())
    }

    @Test func protectedServersAndTheirChildrenAreSkipped() {
        let python = "/Users/me/.venv/bin/python3.14"
        let server = sample(10, python)
        let samples = [server, sample(11, python, parent: 10), sample(12, python, parent: 11), sample(20, python)]
        let planner = StopPlanner(samples: samples, projects: [project(server, kind: .celery, protected: true)])
        let plan = planner.plan(for: [10, 11, 12, 20])
        #expect(plan.targets.map(\.pid) == [20])
        #expect(plan.protectedCount == 3)
    }

    @Test func postgresStopsThroughItsMainProcess() {
        let path = "/opt/homebrew/opt/postgresql@16/bin/postgres"
        let main = sample(10, path)
        let planner = StopPlanner(samples: [main, sample(11, path, parent: 10)],
                                  projects: [project(main, kind: .postgres, protected: false)])
        let plan = planner.plan(for: [10, 11])
        #expect(plan.targets.map(\.pid) == [10])
        #expect(plan.targets.first?.signal == SIGINT)
        #expect(planner.plan(for: [11]).targets.isEmpty)
    }
}
