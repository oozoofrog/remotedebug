import Darwin
import Foundation
import Testing
@testable import MacHostKit

@Suite struct TailscaleCLITests {
    private func run(_ script: String, in dir: TempDir) async throws -> (status: Int32, output: String) {
        let scriptURL = dir.path("tailscale")
        try ("#!/bin/sh\n" + script).write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        let cli = TailscaleCLI(timeout: .milliseconds(250), candidates: [scriptURL.path])
        let start = ContinuousClock.now
        let result = try #require(await cli.run([dir.url.path]))
        #expect(start.duration(to: .now) < .milliseconds(2500))
        return result
    }

    @Test func capturesBothStreams() async throws {
        let dir = try TempDir()
        let result = try await run(#"echo "$TAILSCALE_BE_CLI"; echo error >&2"#, in: dir)
        #expect(result.status == 0)
        #expect(result.output == "1\nerror\n")
    }

    @Test func drainsMoreThanAPipeBuffer() async throws {
        let dir = try TempDir()
        let result = try await run("head -c 262144 /dev/zero", in: dir)
        #expect(result.status == 0)
        #expect(result.output.utf8.count == 262144)
    }

    private func pid(_ file: URL) throws -> pid_t {
        let contents = try String(contentsOf: file, encoding: .utf8)
        let pid = try #require(pid_t(contents.trimmingCharacters(in: .whitespacesAndNewlines)))
        try #require(pid > 1)
        return pid
    }

    @Test(arguments: [false, true])
    func stopsHungProcess(ignoresTermination: Bool) async throws {
        let dir = try TempDir()
        let result = try await run("""
            \(ignoresTermination ? "trap '' TERM" : "")
            echo $$ > "$1/pid"
            exec /bin/sleep 30
            """, in: dir)
        #expect(TailscaleCLI.timedOutStatus == 124)
        #expect(result.status == TailscaleCLI.timedOutStatus)
        #expect(result.output == "tailscale CLI timed out")
        let child = try pid(dir.path("pid"))
        let exited = await eventually { kill(child, 0) == -1 && errno == ESRCH }
        if !exited { kill(child, SIGKILL) }
        #expect(exited)
    }

    @Test(arguments: [false, true])
    func inheritedWriterDoesNotDelayExitOrTimeout(hangs: Bool) async throws {
        let dir = try TempDir()
        defer {
            if let writer = try? pid(dir.path("writer")) { kill(writer, SIGKILL) }
        }
        let result = try await run("""
            (/bin/sleep 30) &
            echo $! > "$1/writer"
            echo done
            \(hangs ? "exec /bin/sleep 30" : "exit 0")
            """, in: dir)
        #expect(result.status == (hangs ? TailscaleCLI.timedOutStatus : 0))
        #expect(result.output == (hangs ? "tailscale CLI timed out" : "done\n"))
    }
}
