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

    @Test("A server started at / answers with an error instead of indexing the disk")
    func serverAtRoot() throws {
        let input = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"usages","arguments":{"target":"src/a.ts"}}}"# + "\n"
        let output = try MCPProcess.run(["mcp"], input: input, directory: URL(fileURLWithPath: "/"), timeout: 20)
        let response = try JSONDecoder().decode(JSONValue.self, from: Data(output.stdout.utf8))
        #expect(response["result"]?["isError"] == .bool(true))
        #expect(output.stdout.contains("outside any project"), "\(output.stdout)")
        #expect(!IndexLocation(repositoryRoot: URL(fileURLWithPath: "/")).hasIndex)
    }
}
