import Foundation
import RepositoryIndex
import Testing
import VesaliusCore
@testable import QueryEngine
@testable import VesaliusCommands
@testable import VesaliusMCP

@Suite("Which repository is served")
struct RepositoryRootTests {
    @Test("The nearest project wins over an indexed parent folder")
    func nearestProjectWins() async throws {
        let (_, parent) = try await RepoFixture.indexed([
            "Outer.swift": "struct Outer {}\n",
            "nested/.git/HEAD": "ref: refs/heads/main\n",
            "nested/Sources/Inner.swift": "struct Inner {}\n",
            "plain/Sources/Loose.swift": "struct Loose {}\n",
        ], name: "nearest")
        let nested = parent.appendingPathComponent("nested")
        #expect(RepositoryEngine.locateRepository(from: nested.appendingPathComponent("Sources")).path == nested.path)
        #expect(RepositoryEngine.locateRepository(from: nested).path == nested.path)
        #expect(RepositoryEngine.locateRepository(from: parent.appendingPathComponent("plain/Sources")).path == parent.path)
    }

    @Test("An indexed folder inside a git repository still wins over the repository")
    func indexedSubfolderWins() async throws {
        let root = try RepoFixture.make([".git/HEAD": "ref: refs/heads/main\n", "apps/web/a.ts": "export const a = 1\n"], name: "subfolder")
        let web = root.appendingPathComponent("apps/web")
        #expect(RepositoryEngine.locateRepository(from: web).path == root.path)
        try await RepositoryEngine(repository: web).index(options: RepoFixture.fastOptions)
        #expect(RepositoryEngine.locateRepository(from: web).path == web.path)
    }

    @Test("The disk, the home folder and the folders above it are never picked")
    func tooBroad() throws {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        for folder in [URL(fileURLWithPath: "/"), home, home.deletingLastPathComponent()] {
            #expect(RepositoryEngine.isTooBroad(folder), "\(folder.path)")
            #expect(throws: EngineError.self) { try RepositoryEngine.locateProject(from: folder) }
            #expect(MCP.servedRepository(flag: nil, environment: [:], directory: folder) == nil)
            #expect(MCP.servedRepository(flag: "", environment: ["CLAUDE_PROJECT_DIR": folder.path], directory: folder) == nil)
            #expect(MCP.servedRepository(flag: folder.path, environment: [:], directory: folder)?.path == folder.path)
            #expect(MCP.servedRepository(flag: nil, environment: ["VESALIUS_REPO": folder.path], directory: folder)?.path == folder.path)
        }
        #expect(!RepositoryEngine.isTooBroad(home.appendingPathComponent("code")))
        let root = try RepoFixture.make(["a.ts": "export const a = 1\n"], name: "narrow")
        #expect(MCP.servedRepository(flag: nil, environment: [:], directory: root)?.path == root.path)
    }

    @Test("The CLI refuses to index the whole disk unless it is named")
    func cliRefusesDisk() throws {
        for arguments in [["index", "-q"], ["usages", "ApiClient"]] {
            let output = try MCPProcess.run(arguments, directory: URL(fileURLWithPath: "/"), timeout: 20)
            #expect(output.status != 0 && output.stderr.contains("/ is not a project"), "\(output.stderr)")
        }
        #expect(!IndexLocation(repositoryRoot: URL(fileURLWithPath: "/")).hasIndex)
    }

    @Test("A server started at / serves the project each call names, and never the disk")
    func serverAtRoot() throws {
        let one = try RepoFixture.make([".git/HEAD": "ref: refs/heads/main\n", "src/a.ts": "export const alpha = 1\n", "src/b.ts": "import { alpha } from './a'\nconsole.log(alpha)\n"], name: "call-one")
        let two = try RepoFixture.make(["src/a.ts": "export const beta = 2\n", "src/c.ts": "import { beta } from './a'\nconsole.log(beta)\n"], name: "call-two")
        func call(_ id: Int, _ arguments: [String: JSONValue]) throws -> String {
            try VesaliusJSON.string(JSONValue.object([
                "jsonrpc": .string("2.0"), "id": .int(Int64(id)), "method": .string("tools/call"),
                "params": .object(["name": .string("usages"), "arguments": .object(arguments)]),
            ]))
        }
        let target = JSONValue.string("src/a.ts")
        let input = try [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"tests","version":"1"}}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
            call(3, ["target": target, "repo": .string(one.path)]),
            call(4, ["target": target, "repo": .string(two.path)]),
            call(5, ["target": target, "repo": .string(one.appendingPathComponent("src").path)]),
            call(6, ["target": target]),
            call(7, ["target": target, "repo": .string("/")]),
            call(8, ["target": target, "repo": .string("src")]),
            call(9, ["target": target, "repo": .string(one.path + "-missing")]),
            call(10, ["target": target, "repo": .string(one.appendingPathComponent("src/a.ts").path)]),
        ].joined(separator: "\n") + "\n"
        let output = try MCPProcess.run(["mcp"], input: input, directory: URL(fileURLWithPath: "/"), timeout: 60)
        let responses = output.stdout.split(separator: "\n").compactMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        func result(_ id: Int) -> JSONValue? { responses.first { $0["id"]?.intValue == id }?["result"] }
        func text(_ id: Int) -> String {
            guard case .array(let content) = result(id)?["content"] ?? .null else { return "" }
            return content.first?["text"]?.stringValue ?? ""
        }

        #expect(result(1)?["instructions"]?.stringValue?.contains("Pass `repo`") == true)
        guard case .array(let tools) = result(2)?["tools"] ?? .null else {
            Issue.record("no tools: \(output.stderr)")
            return
        }
        #expect(tools.count == 5)
        for tool in tools {
            #expect(tool["inputSchema"]?["properties"]?["repo"] != nil)
            guard case .array(let required) = tool["inputSchema"]?["required"] ?? .null else {
                Issue.record("nothing required")
                continue
            }
            #expect(required.contains(.string("repo")))
        }
        for id in [3, 5, 10] { #expect(text(id).contains("src/b.ts") && !text(id).contains("src/c.ts"), "\(id): \(text(id))") }
        #expect(text(4).contains("src/c.ts") && !text(4).contains("src/b.ts"), "\(text(4))")
        for (id, reason) in [(6, "Missing required argument `repo`"), (7, "/ is not a project"), (8, "must be an absolute path"), (9, "-missing")] {
            #expect(result(id)?["isError"] == .bool(true) && text(id).contains(reason), "\(id): \(text(id))")
        }
        #expect(!IndexLocation(repositoryRoot: URL(fileURLWithPath: "/")).hasIndex)
    }

    @Test("Servers keep one coordinator per repository and drop the least recently used")
    func coordinatorCache() throws {
        let roots = try (0..<3).map { try RepoFixture.make(["a.ts": "export const a = \($0)\n"], name: "cache-\($0)") }
        let coordinators = IndexCoordinators(limit: 2) { _ in }
        let first = coordinators.coordinator(for: roots[0])
        let second = coordinators.coordinator(for: roots[1])
        #expect(coordinators.coordinator(for: roots[0]) === first)
        _ = coordinators.coordinator(for: roots[2])
        #expect(coordinators.coordinator(for: roots[0]) === first)
        #expect(coordinators.coordinator(for: roots[1]) !== second)
    }
}
