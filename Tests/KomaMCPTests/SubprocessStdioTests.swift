import Darwin
import Foundation
import KomaCore
import KomaMCPLib
import Testing

@Suite("koma-mcp Subprocess Stdio Transport")
struct SubprocessStdioTests {

    private static func projectRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    /// Locate the built `koma-mcp` executable from the current SwiftPM build products directory.
    private static func findKomaMCPExecutable() -> URL? {
        let fm = FileManager.default

        // 1. Sibling of the currently executing xctest bundle (Debug or Release)
        let bundleURL = Bundle(for: BundleFinder.self).bundleURL
        let siblingCandidate = bundleURL.deletingLastPathComponent().appendingPathComponent("koma-mcp")
        if fm.isExecutableFile(atPath: siblingCandidate.path) {
            return siblingCandidate
        }

        // 2. Standard SwiftPM build paths inside repo .build/
        let root = projectRootURL()
        let directCandidates = [
            root.appendingPathComponent(".build/debug/koma-mcp"),
            root.appendingPathComponent(".build/arm64-apple-macosx/debug/koma-mcp"),
            root.appendingPathComponent(".build/out/Products/Debug/koma-mcp"),
            root.appendingPathComponent(".build/release/koma-mcp"),
            root.appendingPathComponent(".build/arm64-apple-macosx/release/koma-mcp"),
            root.appendingPathComponent(".build/out/Products/Release/koma-mcp"),
        ]
        for candidate in directCandidates where fm.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        return nil
    }

    private final class BundleFinder {}

    @Test("Launches koma-mcp binary over stdio and exchanges valid newline-delimited JSON-RPC 2.0 messages")
    func testSubprocessStdioSession() throws {
        let exeURL = try #require(
            Self.findKomaMCPExecutable(),
            "Could not locate built koma-mcp executable in .build/"
        )

        let tempFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("koma-mcp-stdio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempFolder) }

        let canonicalFolder = tempFolder.standardizedFileURL.resolvingSymlinksInPath()

        let process = Process()
        process.executableURL = exeURL
        process.arguments = ["--headless", "--folder", canonicalFolder.path]
        process.currentDirectoryURL = Self.projectRootURL()

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()

        let messages = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"swift-test","version":"1.0"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{}}"#,
            #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"list_film_profiles","arguments":{}}}"#,
            #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"get_studio_state","arguments":{}}}"#,
        ]

        let inputPayload = messages.joined(separator: "\n") + "\n"
        try stdinPipe.fileHandleForWriting.write(contentsOf: Data(inputPayload.utf8))
        try stdinPipe.fileHandleForWriting.close()

        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let stderrText = String(decoding: stderrData, as: UTF8.self)
        #expect(process.terminationStatus == 0, "koma-mcp exited with \(process.terminationStatus); stderr: \(stderrText)")

        let stdoutText = String(decoding: stdoutData, as: UTF8.self)
        let lines = stdoutText
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)

        // Exactly 5 responses (notifications/initialized must produce NO output line, and zero stray stdout noise!)
        #expect(lines.count == 5, "Expected 5 JSON-RPC lines, got \(lines.count): \(stdoutText)")

        let decoder = JSONDecoder()
        let responses = try lines.map { try decoder.decode(IPCResponse.self, from: Data($0.utf8)) }

        // 1. initialize
        #expect(responses[0].id == .int(1))
        #expect(responses[0].error == nil)
        #expect(responses[0].result?.objectValue?["protocolVersion"]?.stringValue == "2025-03-26")
        #expect(responses[0].result?.objectValue?["serverInfo"]?.objectValue?["name"]?.stringValue == "koma-mcp")

        // 2. ping
        #expect(responses[1].id == .int(2))
        #expect(responses[1].error == nil)
        #expect(responses[1].result == .object([:]))

        // 3. tools/list
        #expect(responses[2].id == .int(3))
        #expect(responses[2].error == nil)
        let tools = try #require(responses[2].result?.objectValue?["tools"]?.arrayValue)
        #expect(tools.count == 12)

        // 4. list_film_profiles (returns valid array; zero synthetic LUTs bundled by default)
        #expect(responses[3].id == .int(4))
        #expect(responses[3].error == nil)
        let profilesResult = try #require(responses[3].result?.objectValue)
        #expect(profilesResult["isError"]?.boolValue == false)
        let profilesText = try #require(profilesResult["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
        let profilesJSON = try decoder.decode(JSONValue.self, from: Data(profilesText.utf8))
        let filmProfiles = try #require(profilesJSON.objectValue?["film_profiles"]?.arrayValue)
        #expect(filmProfiles.count >= 0)

        // 5. get_studio_state
        #expect(responses[4].id == .int(5))
        #expect(responses[4].error == nil)
        let stateResult = try #require(responses[4].result?.objectValue)
        #expect(stateResult["isError"]?.boolValue == false)
        let stateText = try #require(stateResult["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
        let stateJSON = try decoder.decode(JSONValue.self, from: Data(stateText.utf8))
        #expect(stateJSON.objectValue?["mode"]?.stringValue == "headless")
        #expect(stateJSON.objectValue?["open_folder"]?.stringValue == canonicalFolder.path)
    }

    @Test("Responds immediately over persistent open stdio pipe without waiting for EOF")
    func testPersistentOpenStdioPipe() throws {
        let exeURL = try #require(
            Self.findKomaMCPExecutable(),
            "Could not locate built koma-mcp executable in .build/"
        )

        let process = Process()
        process.executableURL = exeURL
        process.arguments = ["--headless"]
        process.currentDirectoryURL = Self.projectRootURL()

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = Pipe()

        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
            }
        }

        func readLineWithTimeout(fd: Int32, timeoutMs: Int32 = 5000) throws -> String? {
            var lineData = Data()
            var byte: UInt8 = 0
            let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
            while Date() < deadline {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let rc = poll(&pfd, 1, 200)
                if rc > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                    let n = Darwin.read(fd, &byte, 1)
                    if n <= 0 { break }
                    if byte == 0x0A {
                        return String(decoding: lineData, as: UTF8.self)
                    }
                    lineData.append(byte)
                }
            }
            return nil
        }

        let outFD = stdoutPipe.fileHandleForReading.fileDescriptor
        // Write initialize WITHOUT closing stdin — must reply immediately!
        let initReq = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"persistent-test","version":"1.0"}}}"# + "\n"
        try stdinPipe.fileHandleForWriting.write(contentsOf: Data(initReq.utf8))

        let initLine = try #require(
            try readLineWithTimeout(fd: outFD),
            "koma-mcp stalled on persistent stdin waiting for EOF during initialize"
        )
        let initResp = try JSONDecoder().decode(IPCResponse.self, from: Data(initLine.utf8))
        #expect(initResp.id == .int(1))
        #expect(initResp.error == nil)

        // Follow up with ping on the same open pipe
        let pingReq = #"{"jsonrpc":"2.0","id":2,"method":"ping"}"# + "\n"
        try stdinPipe.fileHandleForWriting.write(contentsOf: Data(pingReq.utf8))
        let pingLine = try #require(try readLineWithTimeout(fd: outFD))
        let pingResp = try JSONDecoder().decode(IPCResponse.self, from: Data(pingLine.utf8))
        #expect(pingResp.id == .int(2))
        #expect(pingResp.error == nil)

        try stdinPipe.fileHandleForWriting.close()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }
}
