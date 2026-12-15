import Foundation
import QueryEngine
import RepositoryIndex

final class IndexCoordinators: @unchecked Sendable {
    private let limit: Int
    private let log: @Sendable (String) -> Void
    private let lock = NSLock()
    private var recent: [(path: String, coordinator: IndexCoordinator)] = []

    init(limit: Int = 8, log: @escaping @Sendable (String) -> Void) {
        self.limit = limit
        self.log = log
    }

    func coordinator(for repository: URL) -> IndexCoordinator {
        let path = IndexLocation.canonicalRoot(repository).path
        return lock.withLock {
            let known = recent.firstIndex { $0.path == path }.map { recent.remove(at: $0) }
            let entry = known ?? (path, IndexCoordinator(repository: repository, log: log))
            recent.append(entry)
            if recent.count > limit { recent.removeFirst() }
            return entry.coordinator
        }
    }

    static func project(at path: String) throws -> URL {
        let path = (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else {
            throw EngineError.invalidQuery("`repo` must be an absolute path (got \"\(path)\").")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { throw EngineError.repositoryMissing(path) }
        let url = URL(fileURLWithPath: path)
        return try RepositoryEngine.locateProject(from: isDirectory.boolValue ? url : url.deletingLastPathComponent())
    }
}
