import CoreServices
import Foundation

/// Observe directory changes only. The backend owns the scope checks,
/// listing, index transaction and search-revision notification.
@MainActor
final class CatalogEvents {
    static let shared = CatalogEvents()
    private var stream: FSEventStreamRef?
    private var roots: [(physical: String, catalog: String)] = []
    private var pending = Set<String>()
    private var drain: Task<Void, Never>?

    func start(settings: [ResultRow]) {
        guard stream == nil,
              settings.first(where: { $0.id == "files-in-launcher" })?.title != "off"
        else { return }
        let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        let cloud = home + "/Library/Mobile Documents/com~apple~CloudDocs"
        var paths = [home + "/Desktop", home + "/Documents", home + "/Downloads",
                     cloud + "/Desktop", cloud + "/Documents"]
        if let priority = settings.first(where: { $0.id == "file-priority-folders" }) {
            paths += priority.title.split(separator: ";")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }.prefix(8)
        }
        for path in paths where path.hasPrefix("/") && !path.hasPrefix("//") {
            let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            guard url.path != "/", (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            else { continue }
            // Events use the physical spelling even for /var or /tmp.
            roots.append((url.resolvingSymlinksInPath().path, url.path))
        }
        roots.sort { $0.physical.count > $1.physical.count }
        guard !roots.isEmpty else { return }
        let callback: FSEventStreamCallback = { _, _, count, raw, _, _ in
            let paths = raw.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            let batch = (0..<count).map { String(cString: paths[$0]) }
            MainActor.assumeIsolated { CatalogEvents.shared.receive(batch) }
        }
        guard let source = FSEventStreamCreate(
            nil, callback, nil, roots.map { $0.physical } as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)
        ) else { return }
        FSEventStreamSetDispatchQueue(source, .main)
        if FSEventStreamStart(source) {
            stream = source
        } else {
            FSEventStreamInvalidate(source)
            FSEventStreamRelease(source)
        }
    }

    private func receive(_ batch: [String]) {
        guard stream != nil else { return }
        for path in batch {
            guard let root = roots.first(where: {
                path == $0.physical || path.hasPrefix($0.physical + "/")
            }) else { continue }
            pending.insert(root.catalog + path.dropFirst(root.physical.count))
        }
        guard drain == nil else { return }
        drain = Task {
            defer { drain = nil }
            while !Task.isCancelled, let dir = pending.popFirst(),
                  let api = LauncherModel.active?.api {
                _ = try? await api.generated.fs_reconcile(dir: dir)
            }
        }
    }

    func stop() {
        drain?.cancel()
        pending.removeAll()
        guard let stream else { return }
        self.stream = nil
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
