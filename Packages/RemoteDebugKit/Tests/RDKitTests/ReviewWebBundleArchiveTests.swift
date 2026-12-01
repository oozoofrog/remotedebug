import Darwin
import Foundation
import Testing

@testable import RDPackaging

@Suite struct ReviewWebBundleArchiveTests {
    @Test func packAndExtractFolderRoundTrip() throws {
        let tmp = try TempDir("web-bundle-rt")
        let src = tmp.path("site")
        let fm = FileManager.default
        try fm.createDirectory(at: src.appendingPathComponent("assets"), withIntermediateDirectories: true)
        try Data("<!doctype html><html><body><script src=\"assets/app.js\"></script></body></html>".utf8)
            .write(to: src.appendingPathComponent("index.html"))
        try Data("console.log('ok');".utf8).write(to: src.appendingPathComponent("assets/app.js"))
        try Data("junk".utf8).write(to: src.appendingPathComponent(".DS_Store"))

        let zipURL = tmp.path("bundle.zip")
        let packed = try ReviewWebBundleArchive.packFolder(at: src, to: zipURL)
        #expect(packed.entryPoint == "index.html")
        #expect(packed.filePaths == ["assets/app.js", "index.html"])

        let out = tmp.path("extracted")
        let entryURL = try ReviewWebBundleArchive.extractArchive(at: zipURL, to: out, expectedEntryPoint: packed.entryPoint)
        #expect(entryURL.lastPathComponent == "index.html")
        #expect(try String(contentsOf: entryURL, encoding: .utf8).contains("assets/app.js"))
        #expect(fm.fileExists(atPath: out.appendingPathComponent("assets/app.js").path))
        #expect(!fm.fileExists(atPath: out.appendingPathComponent(".DS_Store").path))
    }

    @Test func packSelectsSingleTopLevelHTMLWhenNoIndex() throws {
        let tmp = try TempDir("web-bundle-single")
        let src = tmp.path("report")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try Data("<h1>Report</h1>".utf8).write(to: src.appendingPathComponent("report.html"))

        let zipURL = tmp.path("report.zip")
        let packed = try ReviewWebBundleArchive.packFolder(at: src, to: zipURL)
        #expect(packed.entryPoint == "report.html")
    }

    @Test func packRejectsMissingEntryPoint() throws {
        let tmp = try TempDir("web-bundle-no-html")
        let src = tmp.path("empty")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try Data("body{}".utf8).write(to: src.appendingPathComponent("style.css"))

        #expect(throws: ReviewWebBundleError.missingEntryPoint) {
            _ = try ReviewWebBundleArchive.packFolder(at: src, to: tmp.path("out.zip"))
        }
    }

    @Test func packRejectsSymlinks() throws {
        let tmp = try TempDir("web-bundle-sym")
        let src = tmp.path("site")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try Data("<h1>ok</h1>".utf8).write(to: src.appendingPathComponent("index.html"))
        try Data("secret".utf8).write(to: tmp.path("secret.txt"))
        #expect(symlink(tmp.path("secret.txt").path, src.appendingPathComponent("leak.txt").path) == 0)

        #expect(throws: ReviewWebBundleError.forbiddenFileType("leak.txt")) {
            _ = try ReviewWebBundleArchive.packFolder(at: src, to: tmp.path("out.zip"))
        }
    }

    @Test func extractRejectsSymlinksAndCaseCollisionsAndZipSlip() throws {
        let tmp = try TempDir("web-bundle-extract-sec")
        let symZip = tmp.path("sym.zip")
        do {
            let writer = try ZipWriter(url: symZip)
            try writer.addData(Data("<h1>hi</h1>".utf8), name: "index.html", modified: Date())
            try writer.addSymlink(name: "link.txt", destination: "index.html", modified: Date())
            try writer.finish()
        }
        let dest1 = tmp.path("out1")
        #expect(throws: ZipError.self) {
            _ = try ReviewWebBundleArchive.extractArchive(at: symZip, to: dest1, expectedEntryPoint: "index.html")
        }
        #expect(!FileManager.default.fileExists(atPath: dest1.path))

        let collisionZip = tmp.path("collision.zip")
        do {
            let writer = try ZipWriter(url: collisionZip)
            try writer.addData(Data("<h1>1</h1>".utf8), name: "index.html", modified: Date())
            try writer.addData(Data("a".utf8), name: "App.js", modified: Date())
            try writer.addData(Data("b".utf8), name: "app.js", modified: Date())
            try writer.finish()
        }
        let dest2 = tmp.path("out2")
        #expect(throws: ReviewWebBundleError.caseCollision("app.js")) {
            _ = try ReviewWebBundleArchive.extractArchive(at: collisionZip, to: dest2, expectedEntryPoint: "index.html")
        }

        let slipZip = tmp.path("slip.zip")
        do {
            let writer = try ZipWriter(url: slipZip)
            try writer.addData(Data("<h1>hi</h1>".utf8), name: "index.html", modified: Date())
            try writer.addData(Data("x".utf8), name: "../escape.txt", modified: Date())
            try writer.finish()
        }
        #expect(throws: ZipError.self) {
            _ = try ReviewWebBundleArchive.extractArchive(at: slipZip, to: tmp.path("out3"), expectedEntryPoint: "index.html")
        }
    }
}
