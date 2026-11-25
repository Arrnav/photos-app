import Foundation

/// The server's folders (where originals are stored), built from the list of folders that
/// hold photos. Parent folders that hold no photos themselves are filled in, and a chain of
/// single folders at the top (such as `/data/library/<user>`) is skipped, so browsing starts
/// where the folders begin to branch.
public struct FolderTree: Sendable, Equatable {
    public struct Folder: Sendable, Hashable, Identifiable {
        /// The full path on the server, without a trailing slash.
        public let path: String
        public let name: String
        /// Subfolder paths, sorted by name as Finder sorts them.
        public internal(set) var children: [String]
        /// The folder holds photos itself (not only in subfolders).
        public internal(set) var hasItems: Bool

        public var id: String { path }
    }

    /// The folder Folders opens at.
    public let rootPath: String
    private let folders: [String: Folder]

    /// The top of the tree: a folder with no name above the first path components.
    static let top = ""

    public init(paths: [String]) {
        var folders: [String: Folder] = [Self.top: Folder(path: Self.top, name: "", children: [], hasItems: false)]
        var children: [String: Set<String>] = [:]
        for raw in paths {
            let isAbsolute = raw.hasPrefix("/")
            let parts = raw.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard !parts.isEmpty else { continue }
            var parent = Self.top
            for index in parts.indices {
                let path = (isAbsolute ? "/" : "") + parts[...index].joined(separator: "/")
                if folders[path] == nil {
                    folders[path] = Folder(path: path, name: parts[index], children: [], hasItems: false)
                }
                children[parent, default: []].insert(path)
                parent = path
            }
            folders[parent]?.hasItems = true
        }
        let names = folders.mapValues(\.name)
        for (path, kids) in children {
            folders[path]?.children = kids.sorted { names[$0]!.localizedStandardCompare(names[$1]!) == .orderedAscending }
        }
        var root = Self.top
        while let folder = folders[root], !folder.hasItems, folder.children.count == 1 {
            root = folder.children[0]
        }
        self.rootPath = root
        self.folders = folders
    }

    public var root: Folder { folders[rootPath]! }

    public func folder(at path: String) -> Folder? { folders[path] }

    public func subfolders(of path: String) -> [Folder] {
        (folders[path]?.children ?? []).compactMap { folders[$0] }
    }

    public var isEmpty: Bool { root.children.isEmpty && !root.hasItems }
}
