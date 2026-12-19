import CryptoKit
import Foundation
import RDModels
import Testing

@testable import PhoneClientKit

private func sha(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

private func resource(_ name: String, _ body: String, project: ResourceProject? = nil) -> ResourceDescriptor {
    let digest = sha(body)
    return ResourceDescriptor(id: ResourceDescriptor.makeID(name: name, sha256: digest), name: name, size: Int64(body.utf8.count),
                              sha256: digest, publishedAt: t0, project: project)
}

private func listJSON(_ resources: [ResourceDescriptor]) throws -> String {
    struct List: Encodable { var resources: [ResourceDescriptor] }
    return String(decoding: try RDJSON.encoder().encode(List(resources: resources)), as: UTF8.self)
}

private func scratchDirectory() throws -> URL {
    let base = ProcessInfo.processInfo.environment["RD_TEST_TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        ?? FileManager.default.temporaryDirectory
    let url = base.appendingPathComponent("rd-files-ux-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Documents 폴더와 기록 파일을 임시 폴더에 둔 저장소.
private struct StoreFixture {
    let root: URL
    let store: ReceivedFileStore
    var documents: URL { root.appendingPathComponent("Documents", isDirectory: true) }
    var indexURL: URL { root.appendingPathComponent("index.json") }

    init() throws {
        root = try scratchDirectory()
        let documents = root.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        store = ReceivedFileStore(directory: documents, indexURL: root.appendingPathComponent("index.json"))
    }

    /// 받은 임시 파일을 흉내 낸다.
    func temp(_ body: String) throws -> URL {
        let url = root.appendingPathComponent("temp-\(UUID().uuidString)")
        try Data(body.utf8).write(to: url)
        return url
    }

    /// 사용자가 파일 앱에서 넣은 파일(기록 없음).
    func dropUserFile(_ name: String, _ body: String) throws {
        try Data(body.utf8).write(to: documents.appendingPathComponent(name))
    }

    func text(_ name: String) throws -> String {
        try String(contentsOf: documents.appendingPathComponent(name), encoding: .utf8)
    }

    func file(_ name: String) -> ReceivedFile? {
        store.list().first { $0.name == name }
    }
}

@Suite struct ResourceSnapshotStoreTests {
    @Test func fileStoreKeepsTheSnapshotAcrossInstances() throws {
        let url = try scratchDirectory().appendingPathComponent("nested/resource-snapshot.json")
        let snapshot = ResourceSnapshot(hostID: "h_1", resources: [resource("a.txt", "hello"), resource("b.txt", "world")], loadedAt: t0)
        FileResourceSnapshotStore(fileURL: url).save(snapshot)

        let reopened = FileResourceSnapshotStore(fileURL: url)
        #expect(reopened.load(hostID: "h_1") == snapshot)
        // 다른 Mac의 목록으로 쓰지 않는다.
        #expect(reopened.load(hostID: "h_2") == nil)

        reopened.clear()
        #expect(FileResourceSnapshotStore(fileURL: url).load(hostID: "h_1") == nil)
    }

    @Test func unreadableFileCountsAsNoSnapshot() throws {
        let url = try scratchDirectory().appendingPathComponent("resource-snapshot.json")
        try Data("not json".utf8).write(to: url)
        #expect(FileResourceSnapshotStore(fileURL: url).load(hostID: "h_1") == nil)
    }
}

@MainActor
@Suite struct OfflineResourceCacheTests {
    @Test func restoreShowsTheSavedListWhileTheMacIsUnreachable() async throws {
        let saved = [resource("a.txt", "hello")]
        let loadedAt = t0.addingTimeInterval(-3600)
        let snapshots = MemoryResourceSnapshotStore(ResourceSnapshot(hostID: Harness.pairedHost.hostId, resources: saved, loadedAt: loadedAt))
        let h = Harness(tunnel: .off, storedHost: Harness.pairedHost, resourceSnapshots: snapshots)

        await h.model.restore()

        #expect(h.model.resources == saved)
        #expect(h.model.resourcesLoadedAt == loadedAt)
        #expect(h.model.resourcesFromCache)
        #expect(h.transport.count("GET", "/v1/resources") == 0)
    }

    @Test func withoutASavedListNothingIsShownAsLoaded() async throws {
        let h = Harness(tunnel: .off, storedHost: Harness.pairedHost)
        await h.model.restore()
        #expect(h.model.resources.isEmpty)
        #expect(h.model.resourcesLoadedAt == nil)
        #expect(!h.model.resourcesFromCache)
    }

    @Test func aListSavedForAnotherMacIsIgnored() async throws {
        let snapshots = MemoryResourceSnapshotStore(ResourceSnapshot(hostID: "h_other", resources: [resource("a.txt", "hello")], loadedAt: t0))
        let h = Harness(tunnel: .off, storedHost: Harness.pairedHost, resourceSnapshots: snapshots)
        await h.model.restore()
        #expect(h.model.resources.isEmpty)
        #expect(!h.model.resourcesFromCache)
    }

    @Test func aLiveListReplacesTheSavedOneAndIsSaved() async throws {
        let stale = [resource("old.txt", "old")]
        let fresh = [resource("new.txt", "new")]
        let snapshots = MemoryResourceSnapshotStore(
            ResourceSnapshot(hostID: Harness.pairedHost.hostId, resources: stale, loadedAt: t0.addingTimeInterval(-3600)))
        let h = Harness(storedHost: Harness.pairedHost, resourceSnapshots: snapshots)
        h.serveHostInfoAndBuilds()
        h.transport.on("GET", "/v1/resources", .json(try listJSON(fresh)))

        await h.model.restore()

        #expect(h.model.resources == fresh)
        #expect(!h.model.resourcesFromCache)
        #expect(h.model.resourcesLoadedAt == h.clock.now)
        #expect(snapshots.load(hostID: Harness.pairedHost.hostId) == ResourceSnapshot(hostID: Harness.pairedHost.hostId, resources: fresh, loadedAt: h.clock.now))
    }

    @Test func forgettingTheMacClearsTheSavedList() async throws {
        let snapshots = MemoryResourceSnapshotStore()
        let h = Harness(storedHost: Harness.pairedHost, resourceSnapshots: snapshots)
        h.serveHostInfoAndBuilds()
        h.transport.on("GET", "/v1/resources", .json(try listJSON([resource("a.txt", "hello")])))
        await h.model.restore()
        #expect(snapshots.load(hostID: Harness.pairedHost.hostId) != nil)

        await h.model.forgetHost()

        #expect(snapshots.load(hostID: Harness.pairedHost.hostId) == nil)
        #expect(h.model.resources.isEmpty)
        #expect(h.model.resourcesLoadedAt == nil)
        #expect(!h.model.resourcesFromCache)
    }
}

@Suite struct ReceivedFileIndexTests {
    @Test func legacyIndexIsReadAsAppManagedFilesWithoutAResourceID() throws {
        let f = try StoreFixture()
        try f.dropUserFile("a.txt", "hello")
        try JSONEncoder().encode(["a.txt": sha("hello")]).write(to: f.indexURL)

        let file = try #require(f.file("a.txt"))
        #expect(file.sha256 == sha("hello"))
        #expect(file.isAppManaged)
        #expect(file.resourceID == nil)
    }

    @Test func savingOverALegacyEntryReplacesItAndRecordsTheResource() throws {
        let f = try StoreFixture()
        try f.dropUserFile("a.txt", "hello")
        try JSONEncoder().encode(["a.txt": sha("hello")]).write(to: f.indexURL)
        let updated = resource("a.txt", "hello again")

        let url = try f.store.save(try f.temp("hello again"), as: updated)

        #expect(url.lastPathComponent == "a.txt")
        #expect(try f.text("a.txt") == "hello again")
        #expect(f.store.list().map(\.name) == ["a.txt"])
        let file = try #require(f.file("a.txt"))
        #expect(file.resourceID == updated.id)
        #expect(file.sha256 == updated.sha256)
        #expect(file.isAppManaged)
    }

    @Test func filesWithoutAnIndexEntryAreNotAppManaged() throws {
        let f = try StoreFixture()
        try f.dropUserFile("mine.txt", "mine")
        let file = try #require(f.file("mine.txt"))
        #expect(!file.isAppManaged)
        #expect(file.resourceID == nil)
        #expect(file.sha256 == nil)
    }
}

@Suite struct ReceivedFileCollisionTests {
    @Test func aUsersFileWithTheSameNameIsKeptAndTheDownloadGetsASuffix() throws {
        let f = try StoreFixture()
        try f.dropUserFile("notes.txt", "my own notes")
        let fromMac = resource("notes.txt", "from the Mac")

        let url = try f.store.save(try f.temp("from the Mac"), as: fromMac)

        #expect(url.lastPathComponent == "notes-2.txt")
        #expect(try f.text("notes.txt") == "my own notes")
        #expect(try f.text("notes-2.txt") == "from the Mac")
        #expect(f.file("notes.txt")?.isAppManaged == false)
        #expect(f.file("notes-2.txt")?.resourceID == fromMac.id)
    }

    @Test func aUsersFileWithTheSameContentIsReusedInPlace() throws {
        let f = try StoreFixture()
        try f.dropUserFile("notes.txt", "same")
        let fromMac = resource("notes.txt", "same")

        let url = try f.store.save(try f.temp("same"), as: fromMac)

        #expect(url.lastPathComponent == "notes.txt")
        #expect(f.store.list().map(\.name) == ["notes.txt"])
        #expect(f.file("notes.txt")?.resourceID == fromMac.id)
    }

    @Test func receivingTheSameResourceAgainReplacesItsCopy() throws {
        let f = try StoreFixture()
        let r = resource("a.txt", "hello")
        try f.store.save(try f.temp("hello"), as: r, liveResourceIDs: [r.id])
        let url = try f.store.save(try f.temp("hello"), as: r, liveResourceIDs: [r.id])
        #expect(url.lastPathComponent == "a.txt")
        #expect(f.store.list().map(\.name) == ["a.txt"])
    }

    @Test func aNewVersionReplacesTheCopyOfTheVersionThatLeftTheList() throws {
        let f = try StoreFixture()
        let v1 = resource("a.txt", "one")
        let v2 = resource("a.txt", "two")
        try f.store.save(try f.temp("one"), as: v1, liveResourceIDs: [v1.id])

        let url = try f.store.save(try f.temp("two"), as: v2, liveResourceIDs: [v2.id])

        #expect(url.lastPathComponent == "a.txt")
        #expect(try f.text("a.txt") == "two")
        #expect(f.store.list().map(\.name) == ["a.txt"])
        #expect(f.file("a.txt")?.resourceID == v2.id)
        #expect(f.file("a.txt")?.sha256 == v2.sha256)
    }

    @Test func twoListedResourcesWithTheSameNameKeepSeparateCopies() throws {
        let f = try StoreFixture()
        let inAppA = resource("config.json", "A", project: ResourceProject(id: "aaaaaaaaaaaa", name: "AppA"))
        let inAppB = resource("config.json", "B", project: ResourceProject(id: "bbbbbbbbbbbb", name: "AppB"))
        let live: Set<String> = [inAppA.id, inAppB.id]
        try f.store.save(try f.temp("A"), as: inAppA, liveResourceIDs: live)

        let url = try f.store.save(try f.temp("B"), as: inAppB, liveResourceIDs: live)

        #expect(url.lastPathComponent == "config-2.json")
        #expect(try f.text("config.json") == "A")
        #expect(try f.text("config-2.json") == "B")

        // 같은 항목을 다시 받으면 번호를 더 늘리지 않고 제 사본을 바꾼다.
        let again = try f.store.save(try f.temp("B"), as: inAppB, liveResourceIDs: live)
        #expect(again.lastPathComponent == "config-2.json")
        #expect(Set(f.store.list().map(\.name)) == ["config.json", "config-2.json"])
    }

    @Test func invalidNamesAreRejectedAsInvalidFileNames() throws {
        let f = try StoreFixture()
        let bad = ResourceDescriptor(id: "r_bad", name: "a/b.txt", size: 1, sha256: sha("x"), publishedAt: t0)
        #expect { try f.store.save(try f.temp("x"), as: bad) } throws: { ($0 as? CocoaError)?.code == .fileWriteInvalidFileName }
    }
}

@Suite struct ReceivedFileMatchesTests {
    private func file(_ name: String, _ body: String, resourceID: String? = nil, managed: Bool) -> ReceivedFile {
        ReceivedFile(url: URL(fileURLWithPath: "/docs/\(name)"), size: Int64(body.utf8.count), modifiedAt: nil,
                     sha256: managed ? sha(body) : nil, resourceID: resourceID, isAppManaged: managed)
    }

    @Test func aUsersFileIsNeverAttachedToAMacResourceByName() {
        let r = resource("notes.txt", "from the Mac")
        let mine = file("notes.txt", "my own notes", managed: false)
        let matches = ReceivedFileMatches(resources: [r], files: [mine])
        #expect(matches.copies[r.id] == nil)
        #expect(matches.unmatched == [mine])
    }

    @Test func aCopyIsMatchedByResourceIDEvenUnderAnotherFileName() {
        let r = resource("notes.txt", "from the Mac")
        let mine = file("notes.txt", "my own notes", managed: false)
        let copy = file("notes-2.txt", "from the Mac", resourceID: r.id, managed: true)
        let matches = ReceivedFileMatches(resources: [r], files: [mine, copy])
        #expect(matches.copies[r.id] == copy)
        #expect(matches.unmatched == [mine])
    }

    @Test func aLegacyCopyIsMatchedByName() {
        let r = resource("a.txt", "hello")
        let legacy = file("a.txt", "hello", managed: true)
        let matches = ReceivedFileMatches(resources: [r], files: [legacy])
        #expect(matches.copies[r.id] == legacy)
        #expect(matches.unmatched.isEmpty)
    }

    @Test func theCopyOfAnOlderVersionIsMatchedToTheNewVersionAsOutdated() throws {
        let v1 = resource("a.txt", "one")
        let v2 = resource("a.txt", "two")
        let old = file("a.txt", "one", resourceID: v1.id, managed: true)
        let matches = ReceivedFileMatches(resources: [v2], files: [old])
        let copy = try #require(matches.copies[v2.id])
        #expect(copy == old)
        #expect(!copy.hasContent(of: v2))
    }

    @Test func anotherListedResourcesCopyIsNotBorrowedByName() {
        let inAppA = resource("config.json", "A")
        let inAppB = resource("config.json", "B")
        let copyOfA = file("config.json", "A", resourceID: inAppA.id, managed: true)
        let matches = ReceivedFileMatches(resources: [inAppA, inAppB], files: [copyOfA])
        #expect(matches.copies[inAppA.id] == copyOfA)
        #expect(matches.copies[inAppB.id] == nil)
    }

    @Test func aFileWhoseResourceLeftTheListIsUnmatched() {
        let gone = file("gone.txt", "x", resourceID: "r_gone", managed: true)
        let matches = ReceivedFileMatches(resources: [resource("a.txt", "hello")], files: [gone])
        #expect(matches.copies.isEmpty)
        #expect(matches.unmatched == [gone])
    }
}

@MainActor
@Suite struct CancelDownloadTests {
    @Test func cancellingARunningDownloadClearsItAtOnceAndStopsTheTransfer() async throws {
        let canceller = FakeTransferCanceller()
        let h = Harness(storedHost: Harness.pairedHost, downloader: canceller)
        h.serveHostInfoAndBuilds()
        let r = resource("a.txt", "hello")
        h.transport.on("GET", "/v1/resources", .json(try listJSON([r])))
        h.transport.on("GET", "/v1/resources/\(r.id)", Reply(status: 200, body: "hello", headers: ["X-RD-Protocol": "1"]))
        await h.model.restore()
        var phases: [FileTransferUpdate.Phase] = []
        h.model.onFileTransfer = { phases.append($0.phase) }

        h.transport.hold("GET", "/v1/resources/\(r.id)")
        h.model.download(r)
        await h.waitUntil { h.transport.waiting("GET", "/v1/resources/\(r.id)") == 1 }
        h.model.cancelDownload(r.id)

        #expect(h.model.fileDownloads[r.id] == nil)
        #expect(h.model.fileProgress[r.id] == nil)
        #expect(canceller.cancelled == [r.id])
        #expect(phases == [.receiving, .cancelled])

        // 취소한 뒤에 도착한 내용은 저장하지 않고, 취소를 다시 알리지도 않는다.
        h.transport.release("GET", "/v1/resources/\(r.id)")
        await h.model.waitForBackgroundWork()
        #expect(h.model.receivedFiles.isEmpty)
        #expect(h.model.fileDownloads[r.id] == nil)
        #expect(phases == [.receiving, .cancelled])
    }

    /// 앱을 다시 띄운 뒤 iOS가 넘겨준 전송(이 실행에서 시작한 작업이 없다).
    private func orphanEvents(for r: ResourceDescriptor, body: String) throws -> (progress: FileDownloader.OrphanEvent, finished: FileDownloader.OrphanEvent, file: URL) {
        let context = try RDJSON.encoder().encode(r)
        let file = try scratchDirectory().appendingPathComponent("orphan")
        try Data(body.utf8).write(to: file)
        let response = try #require(HTTPURLResponse(url: URL(string: "https://\(hostFQDN)/v1/resources/\(r.id)")!, statusCode: 200,
                                                    httpVersion: "HTTP/1.1", headerFields: ["X-RD-Protocol": "1"]))
        return (.progress(key: r.id, context: context, received: 2, expected: r.size),
                .finished(key: r.id, context: context, result: .success((file, response))), file)
    }

    @Test func cancellingATransferResumedByTheSystemStopsItAndDropsItsResult() async throws {
        let canceller = FakeTransferCanceller()
        let h = Harness(storedHost: Harness.pairedHost, downloader: canceller)
        let r = resource("a.txt", "hello")
        let events = try orphanEvents(for: r, body: "hello")
        var phases: [FileTransferUpdate.Phase] = []
        h.model.onFileTransfer = { phases.append($0.phase) }

        h.model.handleOrphan(events.progress)
        #expect(h.model.fileDownloads[r.id] == .downloading)
        h.model.cancelDownload(r.id)

        #expect(h.model.fileDownloads[r.id] == nil)
        #expect(h.model.fileProgress[r.id] == nil)
        #expect(canceller.cancelled == [r.id])
        #expect(phases == [.receiving, .cancelled])

        // 멈추기 전에 이미 끝난 전송이 뒤늦게 도착해도 받은 파일로 남기지 않는다.
        h.model.handleOrphan(events.progress)
        h.model.handleOrphan(events.finished)
        #expect(h.model.fileDownloads[r.id] == nil)
        #expect(h.model.receivedFiles.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: events.file.path))
        #expect(phases == [.receiving, .cancelled])
    }

    @Test func aResumedTransferThatIsNotCancelledIsSaved() async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        let r = resource("a.txt", "hello")
        let events = try orphanEvents(for: r, body: "hello")

        h.model.handleOrphan(events.progress)
        h.model.handleOrphan(events.finished)

        #expect(h.model.fileDownloads[r.id] == nil)
        #expect(h.model.receivedFiles.map(\.name) == ["a.txt"])
        #expect(h.model.receivedFiles.first?.resourceID == r.id)
    }

    @Test func cancellingWhenNothingIsBeingReceivedDoesNothing() async throws {
        let canceller = FakeTransferCanceller()
        let h = Harness(storedHost: Harness.pairedHost, downloader: canceller)
        var phases: [FileTransferUpdate.Phase] = []
        h.model.onFileTransfer = { phases.append($0.phase) }
        h.model.cancelDownload("r_nothing")
        #expect(canceller.cancelled.isEmpty)
        #expect(phases.isEmpty)
    }
}

@Suite struct HostAPIErrorMessageTests {
    @Test func localizedDescriptionIsTheUserMessage() {
        let errors = [
            HostAPIError(status: 0, code: HostAPIError.connectionFailedCode, message: "NSURLErrorDomain -1004"),
            HostAPIError(status: 404, code: "resource_not_found", message: "host says resource_not_found"),
            HostAPIError(status: 500, code: "something_new", message: "raw host text"),
        ]
        for error in errors {
            #expect((error as any Error).localizedDescription == error.userMessage)
            #expect((error as any LocalizedError).errorDescription == error.userMessage)
            // 호스트가 보낸 디버깅용 글자는 화면에 나가지 않는다.
            #expect(!(error as any Error).localizedDescription.contains(error.message))
        }
    }
}

@MainActor
@Suite struct FileSaveFailureTests {
    private func download(_ r: ResourceDescriptor, body: String, into store: ReceivedFileStore? = nil) async throws -> FileDownloadState? {
        let h = Harness(storedHost: Harness.pairedHost, receivedFiles: store)
        h.serveHostInfoAndBuilds()
        h.transport.on("GET", "/v1/resources", .json(try listJSON([r])))
        h.transport.on("GET", "/v1/resources/\(r.id)", Reply(status: 200, body: body, headers: ["X-RD-Protocol": "1"]))
        await h.model.restore()
        h.model.download(try #require(h.model.resources.first))
        await h.model.waitForBackgroundWork()
        return h.model.fileDownloads[r.id]
    }

    @Test func anInvalidFileNameAndAFailedWriteGiveDifferentMessages() async throws {
        let invalidName = try await download(resource("bad:name.txt", "hello"), body: "hello")

        // Documents 폴더 자리에 일반 파일이 있어 폴더를 만들지 못한다(쓰기 실패).
        let root = try scratchDirectory()
        let blocked = root.appendingPathComponent("not-a-folder")
        try Data("x".utf8).write(to: blocked)
        let store = ReceivedFileStore(directory: blocked.appendingPathComponent("Documents", isDirectory: true), indexURL: root.appendingPathComponent("index.json"))
        let writeFailed = try await download(resource("a.txt", "hello"), body: "hello", into: store)

        guard case .failed(let nameMessage) = invalidName, case .failed(let writeMessage) = writeFailed else {
            Issue.record("둘 다 실패해야 한다: \(String(describing: invalidName)), \(String(describing: writeFailed))")
            return
        }
        #expect(nameMessage != writeMessage)
        #expect(nameMessage == ClientModel.fileSaveFailedMessage(for: CocoaError(.fileWriteInvalidFileName)))
        #expect(writeMessage == ClientModel.fileSaveFailedMessage(for: CocoaError(.fileWriteOutOfSpace)))
    }
}

@MainActor
@Suite struct FilesErrorTests {
    @Test func aFailedListFetchIsReportedAndKeepsThePreviousList() async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        let r = resource("a.txt", "hello")
        h.transport.on("GET", "/v1/resources", .json(try listJSON([r])))
        await h.model.restore()
        #expect(h.model.filesError == nil)
        let loadedAt = h.model.resourcesLoadedAt

        h.transport.set("GET", "/v1/resources", .error("internal", status: 500))
        h.clock.advance(by: 60)
        await h.model.refresh()

        #expect(h.model.filesError != nil)
        #expect(h.model.resources == [r])
        #expect(h.model.resourcesLoadedAt == loadedAt)
        // 빌드 목록은 받았으므로 빌드 쪽 오류는 없다.
        #expect(h.model.refreshError == nil)

        h.transport.set("GET", "/v1/resources", .json(try listJSON([r])))
        await h.model.refresh()
        #expect(h.model.filesError == nil)
        #expect(h.model.resourcesLoadedAt == h.clock.now)
    }

    @Test func anOlderMacWithoutFilesIsNotAnError() async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        await h.model.restore()
        #expect(h.model.filesError == nil)
        #expect(h.model.resourcesLoadedAt == h.clock.now)
    }

    @Test func theUserCanDismissTheError() async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        h.transport.on("GET", "/v1/resources", .error("internal", status: 500))
        await h.model.restore()
        #expect(h.model.filesError != nil)
        h.model.clearFilesError()
        #expect(h.model.filesError == nil)
    }

    @Test func aDownloadBlockedByTheVPNLeavesAVisibleError() async throws {
        let r = resource("a.txt", "hello")
        let snapshots = MemoryResourceSnapshotStore(ResourceSnapshot(hostID: Harness.pairedHost.hostId, resources: [r], loadedAt: t0))
        let h = Harness(tunnel: .off, storedHost: Harness.pairedHost, resourceSnapshots: snapshots)
        await h.model.restore()
        h.model.clearError()

        h.model.download(try #require(h.model.resources.first))
        await h.model.waitForBackgroundWork()

        #expect(h.model.lastError != nil)
        #expect(h.model.fileDownloads[r.id] != .downloading)
        #expect(h.model.receivedFiles.isEmpty)
    }

    @Test func aFailedDeleteIsReported() async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        h.model.deleteReceivedFile("no/such/name")
        #expect(h.model.filesError != nil)
    }

    @Test func aNotificationForAFileThatLeftTheListIsReported() async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        let r = resource("a.txt", "hello")
        h.transport.on("GET", "/v1/resources", .json(try listJSON([r])))
        await h.model.restore()

        #expect(await h.model.openNotification(PushOpen(target: .files, action: .show, id: r.id)) == .none)
        #expect(h.model.filesError == nil)
        #expect(await h.model.openNotification(PushOpen(target: .files, action: .download, id: r.id)) == .download(r))
        #expect(h.model.filesError == nil)

        #expect(await h.model.openNotification(PushOpen(target: .files, action: .download, id: "r_gone")) == .none)
        #expect(h.model.filesError == ClientModel.notifiedFileMissingMessage)
    }
}
