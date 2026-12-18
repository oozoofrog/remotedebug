import Foundation
import RDModels
import Synchronization
import Testing
@testable import MacHostKit

/// 스킴과 빌드 결과를 정해 둔 가짜 빌더. 빌드하면 DerivedData에 앱을 만든다.
private final class FakeBuilder: ProjectBuilding {
    struct State {
        var schemes: [String] = []
        var failure: ProjectBuildFailure?
        var built: [String] = []
        var onBuild: (@Sendable () throws -> Void)?
        var products: [URL] = []
        /// 스킴을 돌려주기 전에 부른다(느린 읽기를 흉내 낸다).
        var onSchemes: (@Sendable () async throws -> Void)?
    }

    let state = Mutex(State())

    func schemes(container: URL) async throws -> [String] {
        let hook = state.withLock { $0.onSchemes }
        try await hook?()
        return state.withLock { $0.schemes }
    }

    func build(container: URL, scheme: String, log: URL) async throws {
        let (failure, onBuild) = state.withLock { s -> (ProjectBuildFailure?, (@Sendable () throws -> Void)?) in
            s.built.append(scheme)
            return (s.failure, s.onBuild)
        }
        if let failure { throw failure }
        try onBuild?()
    }

    func products(container: URL, scheme: String) async throws -> [URL] { state.withLock { $0.products } }
}

private final class Names: Sendable {
    private let values = Mutex<[String]>([])
    func withLock<R>(_ body: (inout [String]) -> R) -> R { values.withLock { v in body(&v) } }
}

@MainActor
private struct World {
    let tmp: TempDir
    let derived: URL
    let builder = FakeBuilder()
    let imported = Names()
    let model: ProjectsModel

    init() throws {
        tmp = try TempDir("projects")
        derived = tmp.path("DerivedData")
        let imported = self.imported
        model = ProjectsModel(root: tmp.path("state"), builder: builder, scanner: DerivedDataScanner(root: derived),
                              hostStatus: { .init(sharing: true, installPage: "https://mac.example/") }) { url, _ in
            imported.withLock { $0.append(url.lastPathComponent) }
            return .accepted(LibraryBuild(descriptor: sampleDescriptor(bundleId: "com.example.\(url.deletingPathExtension().lastPathComponent)"), sourcePath: url.path))
        }
    }

    func makeProject(_ name: String, workspace: Bool = false) throws -> URL {
        let container = tmp.path("src/\(name)/\(name).\(workspace ? "xcworkspace" : "xcodeproj")")
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        return container.standardizedFileURL
    }

    /// DerivedData에 프로젝트 폴더를 만든다.
    @discardableResult
    func makeDerived(for container: URL, deviceDebug: Bool = true) throws -> URL {
        let dir = derived.appendingPathComponent("\(container.deletingPathExtension().lastPathComponent)-abc")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Build/Intermediates.noindex/XCBuildData"), withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["WorkspacePath": container.path], format: .xml, options: 0)
        try plist.write(to: dir.appendingPathComponent("info.plist"))
        if deviceDebug {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("Build/Products/Debug-iphoneos"), withIntermediateDirectories: true)
        }
        return dir
    }

    func touchBuild(_ dir: URL, at date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: dir.appendingPathComponent("Build/Products/Debug-iphoneos").path)
    }
}

@MainActor
@Suite("ProjectsModel")
struct ProjectsModelTests {
    @Test func locatorFindsContainerInFolderAndPrefersWorkspace() throws {
        let w = try World()
        let project = try w.makeProject("App")
        #expect(ProjectLocator.container(for: project)?.path == project.path)
        #expect(ProjectLocator.container(for: project.deletingLastPathComponent())?.path == project.path)
        // 한 단계 위 폴더에서도 찾는다.
        #expect(ProjectLocator.container(for: w.tmp.path("src"))?.path == project.path)
        let workspace = try w.makeProject("App", workspace: true)
        #expect(ProjectLocator.container(for: project.deletingLastPathComponent())?.path == workspace.path)
        #expect(ProjectLocator.container(for: w.tmp.path("missing")) == nil)
    }

    @Test func parsesSchemesAndBuildArguments() throws {
        let json = Data(#"{"project":{"name":"App","schemes":["App","AppTests"],"targets":["App"]}}"#.utf8)
        #expect(try XcodeBuildTool.parseSchemes(json) == ["App", "AppTests"])
        let workspace = Data(#"{"workspace":{"name":"W","schemes":["One"]}}"#.utf8)
        #expect(try XcodeBuildTool.parseSchemes(workspace) == ["One"])
        let args = XcodeBuildTool.buildArguments(container: URL(fileURLWithPath: "/p/App.xcworkspace"), scheme: "App")
        #expect(args == ["-workspace", "/p/App.xcworkspace", "-scheme", "App", "-configuration", "Debug", "-destination", "generic/platform=iOS", "build"])
        let settings = Data(#"[{"target":"App","buildSettings":{"PLATFORM_NAME":"iphoneos","WRAPPER_EXTENSION":"app","TARGET_BUILD_DIR":"/p/Build/Products/Debug-iphoneos","FULL_PRODUCT_NAME":"App.app"}},{"target":"Watch","buildSettings":{"PLATFORM_NAME":"watchos","WRAPPER_EXTENSION":"app","TARGET_BUILD_DIR":"/p/w","FULL_PRODUCT_NAME":"W.app"}}]"#.utf8)
        #expect(XcodeBuildTool.parseProducts(settings).map(\.path) == ["/p/Build/Products/Debug-iphoneos/App.app"])
        #expect(XcodeBuildTool.failureTail("a\nx.swift:1: error: boom\nb\nx.swift:1: error: boom") == "x.swift:1: error: boom")
    }

    @Test func connectPersistsAndDroppedFolderBuildsTheOnlyScheme() async throws {
        let w = try World()
        let project = try w.makeProject("App")
        let dir = try w.makeDerived(for: project)
        w.builder.state.withLock {
            $0.schemes = ["App"]
            $0.onBuild = { try makeFakeApp(at: dir.appendingPathComponent("Build/Products/Debug-iphoneos/App.app")) }
            $0.products = [dir.appendingPathComponent("Build/Products/Debug-iphoneos/App.app")]
        }
        await w.model.connectAndBuild(project.deletingLastPathComponent())

        #expect(w.model.projects.map(\.container) == [project.path])
        #expect(w.builder.state.withLock { $0.built } == ["App"])
        #expect(w.imported.withLock { $0 } == ["App.app"])
        let report = try #require(w.model.reports[project.path])
        #expect(report.ok && report.published.count == 1)

        // 같은 결과를 다시 빌드하면 다시 게시하지 않는다.
        w.builder.state.withLock { $0.onBuild = nil }
        let again = await w.model.build(w.model.projects[0], scheme: "App")
        #expect(again.ok && again.published.isEmpty)
        #expect(w.imported.withLock { $0.count } == 1)

        // 다시 열어도 목록과 마지막 스킴이 남는다.
        let reopened = ProjectsModel(root: w.tmp.path("state"), builder: w.builder, scanner: DerivedDataScanner(root: w.derived)) { _, _ in nil }
        reopened.load()
        #expect(reopened.projects.map(\.scheme) == ["App"])
    }

    @Test func severalSchemesWaitForChoiceAndFailureKeepsLogTail() async throws {
        let w = try World()
        let project = try w.makeProject("App")
        w.builder.state.withLock { $0.schemes = ["Widget", "Tests"] }
        await w.model.connectAndBuild(project)
        #expect(w.builder.state.withLock { $0.built }.isEmpty)

        w.builder.state.withLock { $0.failure = ProjectBuildFailure(message: "빌드에 실패했습니다.", logTail: "error: boom") }
        let report = await w.model.build(w.model.projects[0], scheme: "Widget")
        #expect(!report.ok && report.logTail == "error: boom")
        #expect(w.model.phases.isEmpty)
    }

    @Test func xcodeActivitySuggestsOnceAndRegisteredProjectImportsSettledBuild() async throws {
        let w = try World()
        let project = try w.makeProject("App")
        let dir = try w.makeDerived(for: project)
        try w.touchBuild(dir, at: Date().addingTimeInterval(1000))
        var notified: [String] = []
        w.model.onSuggestion = { notified.append($0.name) }

        await w.model.scanXcode()
        #expect(w.model.suggestions.isEmpty) // 처음 본 상태는 기준일 뿐이다.
        try w.touchBuild(dir, at: Date().addingTimeInterval(2000))
        await w.model.scanXcode()
        await w.model.scanXcode()
        #expect(w.model.suggestions.map(\.container) == [project.path])
        #expect(notified == ["App"])

        await w.model.register(w.model.suggestions[0])
        #expect(w.model.suggestions.isEmpty && w.model.projects.count == 1)

        // 서명 파일이 없는 앱은 지문이 네 번 그대로일 때 가져온다.
        try makeFakeApp(at: dir.appendingPathComponent("Build/Products/Debug-iphoneos/App.app"))
        for _ in 0..<3 { await w.model.scanXcode() }
        #expect(w.imported.withLock { $0 }.isEmpty)
        await w.model.scanXcode()
        #expect(w.imported.withLock { $0 } == ["App.app"])
        await w.model.scanXcode()
        #expect(w.imported.withLock { $0.count } == 1)
    }

    /// 앱 목록이 빌드를 만든 프로젝트를 찾는다: 빌드 결과 폴더에 있는 원본이나, 그 프로젝트에서 게시한 번들 ID.
    @Test func publishedBuildsKnowTheirProject() async throws {
        let w = try World()
        let project = try w.makeProject("App")
        let dir = try w.makeDerived(for: project)
        let app = dir.appendingPathComponent("Build/Products/Debug-iphoneos/App.app")
        w.builder.state.withLock {
            $0.schemes = ["App"]
            $0.onBuild = { try makeFakeApp(at: app) }
            $0.products = [app]
        }
        await w.model.connectAndBuild(project)
        let connected = try #require(w.model.projects.first)
        #expect(w.model.owner(sourcePath: app.path, bundleId: "com.example.Unknown")?.id == connected.id, "빌드 결과 폴더")
        #expect(w.model.owner(sourcePath: "/elsewhere/App.app", bundleId: "com.example.App")?.id == connected.id, "게시한 번들 ID")
        #expect(w.model.owner(sourcePath: "/elsewhere/Other.app", bundleId: "com.example.Other") == nil)

        // 다시 열면 검사 전에도 번들 ID로 찾는다.
        let reopened = ProjectsModel(root: w.tmp.path("state"), builder: w.builder, scanner: DerivedDataScanner(root: w.derived)) { _, _ in nil }
        reopened.load()
        #expect(reopened.owner(sourcePath: "/elsewhere/App.app", bundleId: "com.example.App")?.id == connected.id)

        w.model.remove(connected)
        #expect(w.model.owner(sourcePath: app.path, bundleId: "com.example.App") == nil)
    }

    /// 프로젝트 폴더가 사라지면 검사와 스킴 읽기가 그것을 알린다.
    @Test func missingProjectFolderIsNoticed() async throws {
        let w = try World()
        let project = try w.makeProject("App")
        let connected = try #require(await w.model.connect(project))
        await w.model.scanXcode()
        #expect(w.model.missingProjects.isEmpty)

        try FileManager.default.removeItem(at: project.deletingLastPathComponent())
        await w.model.scanXcode()
        #expect(w.model.missingProjects == [connected.id])

        let other = try #require(await w.model.connect(try w.makeProject("Gone")))
        try FileManager.default.removeItem(at: other.containerURL.deletingLastPathComponent())
        w.builder.state.withLock { $0.onSchemes = { throw ProjectBuildFailure(message: "스킴 목록을 읽지 못했습니다.") } }
        #expect(await w.model.loadSchemes(for: other).isEmpty)
        #expect(w.model.missingProjects.contains(other.id))
        w.model.remove(other)
        #expect(!w.model.missingProjects.contains(other.id))
    }

    /// 오래 걸리는 스킴 읽기를 멈추고 다시 읽는다. 멈춘 읽기는 상태를 건드리지 않는다.
    @Test(.timeLimit(.minutes(1)))
    func slowSchemeLoadCanBeRetried() async throws {
        let w = try World()
        let connected = try #require(await w.model.connect(try w.makeProject("App")))
        w.builder.state.withLock {
            $0.schemes = ["App"]
            $0.onSchemes = { try await Task.sleep(for: .seconds(60)) }
        }
        let first = Task { await w.model.loadSchemes(for: connected) }
        while w.model.schemeLoadStarted[connected.id] == nil { await Task.yield() }
        #expect(w.model.phases[connected.id] == .loadingSchemes)

        w.builder.state.withLock { $0.onSchemes = nil }
        #expect(await w.model.retrySchemes(for: connected) == ["App"])
        _ = await first.value
        #expect(w.model.schemes[connected.id] == ["App"])
        #expect(w.model.phases[connected.id] == nil)
        #expect(w.model.schemeLoadStarted[connected.id] == nil)
        #expect(w.model.reports[connected.id] == nil, "멈춘 읽기의 오류를 남기지 않는다")
    }

    @Test func dismissedProjectIsNotSuggestedAgain() async throws {
        let w = try World()
        let project = try w.makeProject("App")
        let dir = try w.makeDerived(for: project)
        try w.touchBuild(dir, at: Date().addingTimeInterval(1000))
        await w.model.scanXcode()
        try w.touchBuild(dir, at: Date().addingTimeInterval(2000))
        await w.model.scanXcode()
        w.model.dismiss(try #require(w.model.suggestions.first))
        try w.touchBuild(dir, at: Date().addingTimeInterval(3000))
        await w.model.scanXcode()
        #expect(w.model.suggestions.isEmpty)
    }

    @Test func agentScriptRoundTripAndProjectFiles() async throws {
        let w = try World()
        let project = try w.makeProject("App")
        let dir = try w.makeDerived(for: project)
        w.builder.state.withLock {
            $0.schemes = ["App"]
            $0.onBuild = { try makeFakeApp(at: dir.appendingPathComponent("Build/Products/Debug-iphoneos/App.app")) }
            $0.products = [dir.appendingPathComponent("Build/Products/Debug-iphoneos/App.app")]
        }
        w.model.installAgentScript(bundleID: "com.example.none")

        // 실제 스크립트를 실행하고, 앱 쪽 처리를 돌린다.
        let process = Process()
        process.executableURL = w.model.agentScript
        process.arguments = ["build", project.deletingLastPathComponent().path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        // 스크립트는 1초 간격으로 응답을 확인한다. 최대 30초 기다리고, 그래도 안 끝나면 끝낸다.
        let deadline = Date().addingTimeInterval(30)
        while process.isRunning, Date() < deadline {
            w.model.processAgentRequests()
            try await Task.sleep(for: .milliseconds(50))
        }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0, "\(output)")
        #expect(output.contains(#""ok":true"#) && output.contains(#""installPage":"https://mac.example/""#) && output.contains("com.example.App"))

        let unknown = await w.model.handleAgentRequest("nope\n\n\n")
        #expect(!unknown.ok)
        let missing = await w.model.handleAgentRequest("build\n\(w.tmp.path("nowhere").path)\n\n")
        #expect(!missing.ok && w.model.lastError == nil)
        #expect(await !w.model.handleAgentRequest("pair\n\n\n").ok)

        let expires = Date(timeIntervalSince1970: 1_800_000_000)
        let pairing = ProjectsModel(root: w.tmp.path("state-pair"), builder: w.builder, scanner: DerivedDataScanner(root: w.derived),
                                    openPairing: { .success(.init(code: "K7M2-9QXD", installPage: "https://h/#code=K7M29QXD", expiresAt: expires)) }) { _, _ in nil }
        let paired = await pairing.handleAgentRequest("pair\n\n\n")
        #expect(paired.ok && paired.pairing?.installPage == "https://h/#code=K7M29QXD" && paired.pairing?.code == "K7M2-9QXD")

        let decided = Names()
        let waiting = ProjectsModel.PairRequestInfo(requestId: "pr_1", deviceName: "iPhone", nodeName: "rd-phone-1", loginName: "me@", expiresAt: expires)
        let answering = ProjectsModel(root: w.tmp.path("state-answer"), builder: w.builder, scanner: DerivedDataScanner(root: w.derived),
                                      pairingRequests: .init(list: { decided.withLock { $0.isEmpty } ? [waiting] : [] },
                                                             deny: { id in decided.withLock { $0.append(id) }; return nil })) { _, _ in nil }
        #expect(await answering.handleAgentRequest("requests\n\n\n").requests == [waiting])
        // 허용 명령은 오류로 끝나고 요청은 그대로 남는다.
        let approve = await answering.handleAgentRequest("approve\npr_1\n\n")
        #expect(!approve.ok && approve.error == ProjectsModel.approveInMacApp && approve.requests == [waiting])
        #expect(decided.withLock { $0 }.isEmpty)
        #expect(await !answering.handleAgentRequest("deny\npr_other\n\n").ok)
        #expect(await answering.handleAgentRequest("deny\npr_1\n\n").ok)
        #expect(decided.withLock { $0 } == ["pr_1"])

        // 프로젝트 폴더에 스킬과 AGENTS.md 단락을 쓴다. 두 번 써도 단락은 하나다.
        let folder = project.deletingLastPathComponent()
        try Data("# 기존 안내\n".utf8).write(to: folder.appendingPathComponent("AGENTS.md"))
        #expect(w.model.connectAgents(for: w.model.projects[0]).count == 2)
        #expect(w.model.connectAgents(for: w.model.projects[0]).count == 1)
        let agents = try String(contentsOf: folder.appendingPathComponent("AGENTS.md"), encoding: .utf8)
        #expect(agents.hasPrefix("# 기존 안내\n") && agents.components(separatedBy: AgentScript.blockStart).count == 2)
        let skill = try String(contentsOf: folder.appendingPathComponent(".claude/skills/remotedebug/SKILL.md"), encoding: .utf8)
        #expect(skill.contains(w.model.agentScript.path) && skill.contains(project.path))
    }
}

@MainActor
@Suite("ResourceAreaCommands")
struct ResourceAreaCommandTests {
    /// 보낸 항목과 구역을 기억하는 가짜 통로.
    final class Sent {
        var files: [ResourceDescriptor] = []
        func add(_ name: String, link: String? = nil, project: ResourceProject?) -> ResourceDescriptor {
            let r = ResourceDescriptor(id: ResourceDescriptor.makeID(name: name, sha256: "00"), name: name, size: 1, sha256: "00",
                                       publishedAt: Date(timeIntervalSince1970: 1_790_000_000), link: link, project: project)
            files.removeAll { $0.id == r.id }
            files.insert(r, at: 0)
            return r
        }
    }

    private func make(_ tmp: TempDir, sent: Sent) -> ProjectsModel {
        ProjectsModel(
            root: tmp.path("state"), builder: FakeBuilder(), scanner: DerivedDataScanner(root: tmp.path("DerivedData")),
            fileSharing: .init(
                list: { sent.files },
                share: { url, project in .success(sent.add(url.lastPathComponent, project: project)) },
                remove: { id in sent.files.removeAll { $0.id == id } },
                shareLink: { url, title, project in .success(sent.add(title ?? "링크", link: url.absoluteString, project: project)) })
        ) { _, _ in nil }
    }

    private func project(_ tmp: TempDir, _ name: String, in folder: String? = nil) throws -> URL {
        let container = tmp.path("src/\(folder ?? name)/\(name).xcodeproj")
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        return container.standardizedFileURL
    }

    @Test func pushLinkAndFilesResolveTheProjectArea() async throws {
        let tmp = try TempDir("area-commands")
        let sent = Sent()
        let model = make(tmp, sent: sent)
        let app = try #require(await model.connect(try project(tmp, "SampleApp")))
        let tool = try #require(await model.connect(try project(tmp, "Tool")))
        let area = app.resourceArea
        // id는 에이전트 요청 화면이 쓰는 프로젝트 id와 같은 규칙이고 경로가 들어 있지 않다.
        #expect(area.id == AgentDesk.Project(name: app.name, folder: app.folder).id)
        #expect(area.name == "SampleApp" && !area.id.contains("/"))

        // 이름(대소문자 무시), 프로젝트 파일 경로, 폴더 경로로 찾는다. 비우면 공통(nil)이다.
        #expect(try model.resourceArea(named: "sampleapp").get() == area)
        #expect(try model.resourceArea(named: app.container).get() == area)
        #expect(try model.resourceArea(named: tool.folder.path).get() == tool.resourceArea)
        #expect(try model.resourceArea(named: "").get() == nil)
        #expect(try model.resourceArea(named: "공통").get() == nil)

        // 없는 프로젝트·경로는 오류에 쓸 수 있는 이름을 알려 준다.
        if case .failure(let missing) = model.resourceArea(named: "Nope") {
            let text = missing.message
            #expect(text.contains("Nope") && text.contains("SampleApp") && text.contains("Tool") && text.contains("공통"), "\(text)")
        } else {
            Issue.record("없는 프로젝트 이름인데 성공함")
        }
        if case .failure(let badPath) = model.resourceArea(named: tmp.path("src/Else/Else.xcodeproj").path) {
            #expect(badPath.message.contains("SampleApp, Tool"))
        } else {
            Issue.record("연결하지 않은 경로인데 성공함")
        }

        if FilesFeature.isEnabled {
            // 파일 공유 통로(push·link·files)도 이름(대소문자 무시), 경로, 공통으로 찾는다.
            #expect(await model.handleAgentRequest("push\n/f/a.png\n\nsampleapp\n").file?.project == area)
            #expect(await model.handleAgentRequest("push\n/f/b.png\n\n\(app.container)\n").file?.project == area)
            #expect(await model.handleAgentRequest("push\n/f/c.png\n\n\(tool.folder.path)\n").file?.project == tool.resourceArea)
            #expect(await model.handleAgentRequest("link\nhttps://example.com/docs\n문서\nTool\n").file?.project == tool.resourceArea)
            let common = await model.handleAgentRequest("push\n/f/d.png\n\n")
            #expect(common.ok && common.file?.project == nil)
            #expect(await model.handleAgentRequest("link\nhttps://example.com\n\n공통\n").file?.project == nil)

            let count = sent.files.count
            for request in ["push\n/f/e.png\n\nNope\n", "link\nhttps://example.com/x\n\nNope\n", "files\n\n\nNope\n"] {
                let missing = await model.handleAgentRequest(request)
                #expect(!missing.ok)
                let text = try #require(missing.error)
                #expect(text.contains("Nope") && text.contains("SampleApp") && text.contains("Tool") && text.contains("공통"), "\(text)")
            }
            let badPath = await model.handleAgentRequest("push\n/f/e.png\n\n\(tmp.path("src/Else/Else.xcodeproj").path)\n")
            #expect(!badPath.ok && badPath.error?.contains("SampleApp, Tool") == true)
            #expect(sent.files.count == count)

            #expect(await model.handleAgentRequest("files\n\n\n").files?.count == 6)
            #expect(await model.handleAgentRequest("files\n\n\nSampleApp\n").files?.map(\.name) == ["b.png", "a.png"])
            #expect(await model.handleAgentRequest("files\n\n\n\(tool.container)\n").files?.map(\.name) == ["문서", "c.png"])
            #expect(await model.handleAgentRequest("files\n\n\n공통\n").files?.map(\.name) == ["링크", "d.png"])
            let response = await model.handleAgentRequest("files\n\n\nSampleApp\n")
            let json = String(decoding: try JSONEncoder().encode(response), as: UTF8.self)
            #expect(json.contains(#""project":{"id":"\#(area.id)","name":"SampleApp"}"#) || json.contains(#""project":{"name":"SampleApp","id":"\#(area.id)"}"#))
            #expect(!json.contains(app.folder.path))

            model.remove(app)
            #expect(await model.handleAgentRequest("files\n\n\nSampleApp\n").files?.map(\.name) == ["b.png", "a.png"])
            #expect(await !model.handleAgentRequest("push\n/f/f.png\n\nSampleApp\n").ok)
        } else {
            // files 거르기 및 연결 해제 뒤 저장된 구역 이름으로 조회.
            let now = Date()
            let hash = String(repeating: "0", count: 64)
            let list = [
                ResourceDescriptor(id: "r_1", name: "a.png", size: 1, sha256: hash, publishedAt: now, project: area),
                ResourceDescriptor(id: "r_2", name: "c.png", size: 1, sha256: hash, publishedAt: now, project: tool.resourceArea),
                ResourceDescriptor(id: "r_3", name: "d.png", size: 1, sha256: hash, publishedAt: now, project: nil),
            ]
            #expect(try model.resources(list, inArea: "").get().count == 3)
            #expect(try model.resources(list, inArea: "SampleApp").get().map(\.name) == ["a.png"])
            #expect(try model.resources(list, inArea: tool.container).get().map(\.name) == ["c.png"])
            #expect(try model.resources(list, inArea: "공통").get().map(\.name) == ["d.png"])

            model.remove(app)
            #expect(try model.resources(list, inArea: "SampleApp").get().map(\.name) == ["a.png"])
            if case .success = model.resourceArea(named: "SampleApp") {
                Issue.record("연결 해제된 프로젝트가 구역으로 잡힘")
            }

            let pushResp = await model.handleAgentRequest("push\n/f/a.png\n\nsampleapp\n")
            let linkResp = await model.handleAgentRequest("link\nhttps://example.com/docs\n문서\nTool\n")
            let filesResp = await model.handleAgentRequest("files\n\n\nSampleApp\n")
            let unpushResp = await model.handleAgentRequest("unpush\nr_1\n\n")
            #expect(!pushResp.ok && pushResp.error?.contains("remotedebug_review_request") == true)
            #expect(!linkResp.ok && linkResp.error?.contains("remotedebug_review_request") == true)
            #expect(!filesResp.ok && filesResp.error?.contains("remotedebug_reviews") == true)
            #expect(!unpushResp.ok && unpushResp.error?.contains("remotedebug_review_withdraw") == true)
            #expect(sent.files.isEmpty)
        }
    }

    @Test func sameNameNeedsThePathAndNoProjectsSaysSo() async throws {
        let tmp = try TempDir("area-ambiguous")
        let sent = Sent()
        let model = make(tmp, sent: sent)
        if case .failure(let none) = model.resourceArea(named: "App") {
            #expect(none.message.contains("연결한 프로젝트가 없습니다"))
        } else {
            Issue.record("연결한 프로젝트가 없는데 성공함")
        }

        let first = try #require(await model.connect(try project(tmp, "App", in: "one")))
        let second = try #require(await model.connect(try project(tmp, "App", in: "two")))
        #expect(first.resourceArea.id != second.resourceArea.id)
        if case .failure(let ambiguous) = model.resourceArea(named: "App") {
            #expect(ambiguous.message.contains(first.container) && ambiguous.message.contains(second.container))
        } else {
            Issue.record("동명 프로젝트 모호성 오류가 나지 않음")
        }
        #expect(try model.resourceArea(named: second.container).get() == second.resourceArea)
    }

    @Test func scriptPassesTheProjectAsTheFourthLine() async throws {
        let tmp = try TempDir("area-script")
        let model = make(tmp, sent: Sent())
        model.installAgentScript(bundleID: "com.example.none")
        func run(_ arguments: [String]) async throws -> String {
            let process = Process()
            process.executableURL = model.agentScript
            process.arguments = arguments
            process.standardOutput = Pipe()
            try process.run()
            // 요청 파일을 읽고 응답을 써 준다.
            var request = ""
            let deadline = Date().addingTimeInterval(30)
            while process.isRunning, Date() < deadline {
                for item in (try? FileManager.default.contentsOfDirectory(at: model.requestsDir, includingPropertiesForKeys: nil)) ?? [] where item.pathExtension == "req" {
                    request = try String(contentsOf: item, encoding: .utf8)
                    try FileManager.default.removeItem(at: item)
                    try Data(#"{"ok":true}"#.utf8).write(to: model.responsesDir.appendingPathComponent(item.deletingPathExtension().lastPathComponent + ".json"))
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            return request
        }
        #expect(try await run(["push", "/f/a.png", "Sample App"]) == "push\n/f/a.png\n\nSample App\n")
        #expect(try await run(["push", "/f/a.png"]) == "push\n/f/a.png\n\n\n")
        #expect(try await run(["link", "https://example.com", "문서", "Tool"]) == "link\nhttps://example.com\n문서\nTool\n")
        #expect(try await run(["files", "Tool"]) == "files\n\n\nTool\n")
        #expect(try await run(["files"]) == "files\n\n\n\n")
        #expect(try await run(["build", "/p", "App"]) == "build\n/p\nApp\n\n")
        #expect(try await run(["build", "/p", "App", "로그인 고침\n- 목록 정렬"]) == "build\n/p\nApp\n로그인 고침\n- 목록 정렬\n")
        let notesFile = tmp.path("notes.txt")
        try Data("파일에 적은 내역\n".utf8).write(to: notesFile)
        #expect(try await run(["build", "/p", "App", notesFile.path]) == "build\n/p\nApp\n파일에 적은 내역\n")
    }
}

@Suite("AgentIntegration")
struct AgentIntegrationTests {
    private func object(_ data: Data?) throws -> [String: Any] {
        let data = try #require(data)
        let value = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return try #require(value)
    }

    @Test func mcpServerAnswersInitializeListAndCall() async throws {
        let calls = Mutex<[String]>([])
        let server = AgentMCPServer { command, path, scheme, project in
            calls.withLock { $0.append("\(command)|\(path)|\(scheme)" + (project.isEmpty ? "" : "|\(project)")) }
            return Data((command == "build" ? #"{"ok":true,"report":{"ok":true}}"# : #"{"ok":false,"error":"x"}"#).utf8)
        }
        let initialized = try object(await server.handle(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#.utf8)))
        let result = try #require(initialized["result"] as? [String: Any])
        #expect(result["protocolVersion"] as? String == "2025-03-26")
        #expect(await server.handle(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)) == nil)

        let listed = try object(await server.handle(Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.utf8)))
        let tools = try #require((listed["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        var expectedTools = ["remotedebug_status", "remotedebug_pairing_code", "remotedebug_pairing_offer", "remotedebug_pair_requests", "remotedebug_pair_decide", "remotedebug_push_file", "remotedebug_push_link", "remotedebug_files", "remotedebug_schemes", "remotedebug_build", "remotedebug_feedback_setup", "remotedebug_update_setup", "remotedebug_feedback_checklist", "remotedebug_feedback_issue", "remotedebug_device_logs", "remotedebug_import_diagnostics", "remotedebug_crash_logs", "remotedebug_review_request", "remotedebug_reviews", "remotedebug_review_withdraw", "remotedebug_review_redeliver"]
        if !FilesFeature.isEnabled {
            expectedTools.removeAll { ["remotedebug_push_file", "remotedebug_push_link", "remotedebug_files"].contains($0) }
        }
        #expect(tools.compactMap { $0["name"] as? String } == expectedTools)

        let built = try object(await server.handle(Data(#"{"jsonrpc":"2.0","id":"a","method":"tools/call","params":{"name":"remotedebug_build","arguments":{"project_path":"/p","scheme":"App"}}}"#.utf8)))
        #expect((built["result"] as? [String: Any])?["isError"] as? Bool == false)
        #expect(built["id"] as? String == "a")
        let failed = try object(await server.handle(Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"remotedebug_status"}}"#.utf8)))
        #expect((failed["result"] as? [String: Any])?["isError"] as? Bool == true)
        #expect(calls.withLock { $0 } == ["build|/p|App", "status||"])

        // 업데이트 내역은 넷째 값으로 줄바꿈까지 그대로 넘긴다.
        calls.withLock { $0.removeAll() }
        _ = await server.handle(Data(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"remotedebug_build","arguments":{"project_path":"/p","scheme":"App","release_notes":"로그인 고침\n- 목록 정렬"}}}"#.utf8))
        #expect(calls.withLock { $0 } == ["build|/p|App|로그인 고침\n- 목록 정렬"])
        let buildTool = try #require(tools.first { $0["name"] as? String == "remotedebug_build" })
        #expect((((buildTool["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])?["release_notes"] as? [String: Any])?["type"] as? String == "string")

        // 구역(project)은 넷째 값으로 넘긴다. 줄바꿈은 빈칸으로 바꾼다.
        calls.withLock { $0.removeAll() }
        let pushRes = try object(await server.handle(Data(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"remotedebug_push_file","arguments":{"file_path":"/f/a.png","project":"Sample\nApp"}}}"#.utf8)))
        let linkRes = try object(await server.handle(Data(#"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"remotedebug_push_link","arguments":{"url":"https://example.com","title":"문서","project":"/p/App.xcodeproj"}}}"#.utf8)))
        let linkCommonRes = try object(await server.handle(Data(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"remotedebug_push_link","arguments":{"url":"https://example.com"}}}"#.utf8)))
        let filesRes = try object(await server.handle(Data(#"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"remotedebug_files","arguments":{"project":"공통"}}}"#.utf8)))
        if FilesFeature.isEnabled {
            #expect(calls.withLock { $0 } == ["push|/f/a.png||Sample App", "link|https://example.com|문서|/p/App.xcodeproj", "link|https://example.com|", "files|||공통"])
            for name in ["remotedebug_push_file", "remotedebug_push_link", "remotedebug_files"] {
                let schema = tools.first { $0["name"] as? String == name }?["inputSchema"] as? [String: Any]
                #expect((schema?["properties"] as? [String: Any])?["project"] != nil, "\(name)")
                #expect((schema?["required"] as? [String])?.contains("project") == false, "\(name)")
            }
        } else {
            #expect(calls.withLock { $0 }.isEmpty)
            for res in [pushRes, linkRes, linkCommonRes, filesRes] {
                let resultObj = try #require(res["result"] as? [String: Any])
                #expect(resultObj["isError"] as? Bool == true)
                let text = ((resultObj["content"] as? [[String: Any]])?.first)?["text"] as? String ?? ""
                #expect(text.contains("remotedebug_review"), "\(text)")
            }
        }

        // 페어링 도구는 허용 시도를 앱의 approve 명령으로 넘기고(앱은 오류로 답한다), 설명은 허용이 Mac 앱에서만 된다고 알린다.
        calls.withLock { $0.removeAll() }
        let approve = try object(await server.handle(Data(#"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"remotedebug_pair_decide","arguments":{"request_id":"pr_1","approve":true}}}"#.utf8)))
        #expect((approve["result"] as? [String: Any])?["isError"] as? Bool == true)
        #expect(calls.withLock { $0 } == ["approve|pr_1|"])
        let decide = tools.first { $0["name"] as? String == "remotedebug_pair_decide" }?["description"] as? String ?? ""
        #expect(decide.contains("허용은 할 수 없다") && decide.contains("Mac 앱"))

        let unknown = try object(await server.handle(Data(#"{"jsonrpc":"2.0","id":4,"method":"nope"}"#.utf8)))
        #expect(unknown["error"] != nil)
    }

    @Test func installerWritesSkillAndRegistersServer() async throws {
        let tmp = try TempDir("agent-install")
        let commands = Mutex<[String]>([])
        let installer = AgentInstaller(home: tmp.path("home"), serverPath: "/Applications/Remote Debug.app/Contents/MacOS/RemoteDebug", scriptPath: "/s/rd") { command in
            commands.withLock { $0.append(command) }
            return (command == "command -v codex" ? 1 : 0, "")
        }
        #expect(!installer.isInstalled(.claude))
        #expect(await installer.install(.claude).ok)
        #expect(installer.isInstalled(.claude))
        let skill = try String(contentsOf: installer.skillFile(.claude), encoding: .utf8)
        #expect(skill.contains("remotedebug_build") && skill.contains("'/s/rd' build"))
        #expect(commands.withLock { $0.last }?.hasSuffix("claude mcp add --scope user remotedebug -- '/Applications/Remote Debug.app/Contents/MacOS/RemoteDebug' --mcp") == true)

        // CLI가 없으면 스킬만 설치하고 그렇게 알린다.
        let codex = await installer.install(.codex)
        #expect(!codex.ok && installer.isInstalled(.codex))
        #expect(await installer.uninstall(.codex).ok && !installer.isInstalled(.codex))

        // Antigravity 설치·제거 확인.
        #expect(await installer.install(.antigravity).ok)
        #expect(installer.isInstalled(.antigravity))
        #expect(commands.withLock { $0.last }?.hasSuffix("agy mcp add remotedebug -- '/Applications/Remote Debug.app/Contents/MacOS/RemoteDebug' --mcp") == true)
        #expect(await installer.uninstall(.antigravity).ok && !installer.isInstalled(.antigravity))

        // 이미 설치된 전역 스킬만 최신으로 동기화하고, 없는 폴더나 다른 이름 스킬은 건드리지 않는다.
        let home = tmp.path("refresh-home")
        let agentsSkill = home.appendingPathComponent(".agents/skills/remotedebug/SKILL.md")
        let claudeSkill = home.appendingPathComponent(".claude/skills/remotedebug/SKILL.md")
        let customSkill = home.appendingPathComponent(".codex/skills/remotedebug/SKILL.md")
        try FileManager.default.createDirectory(at: agentsSkill.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: claudeSkill.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: customSkill.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("---\nname: remotedebug\n---\nold\n".utf8).write(to: agentsSkill)
        try Data("---\nname: \"remotedebug\"\n---\nold2\n".utf8).write(to: claudeSkill)
        try Data("---\nname: custom-tool\n---\nkeep\n".utf8).write(to: customSkill)

        let refreshed = AgentInstaller.refreshInstalledSkills(home: home, scriptPath: "/s/rd")
        #expect(Set(refreshed.map(\.path)) == [agentsSkill.path, claudeSkill.path])
        #expect(try String(contentsOf: agentsSkill, encoding: .utf8).contains("ORCA_AGENT_SESSION_ID"))
        #expect(try String(contentsOf: claudeSkill, encoding: .utf8).contains("autoDelivery"))
        #expect(try String(contentsOf: customSkill, encoding: .utf8) == "---\nname: custom-tool\n---\nkeep\n")
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".gemini/config/skills/remotedebug/SKILL.md").path))
    }
}
