@testable import CloudCore
import Testing

@Suite struct FolderTreeTests {
    @Test func skipsTheSingleChainAtTheTop() {
        let tree = FolderTree(paths: [
            "/data/library/user/2024/Trip",
            "/data/library/user/2024/Home",
            "/data/library/user/2025",
        ])
        #expect(tree.rootPath == "/data/library/user")
        #expect(tree.subfolders(of: tree.rootPath).map(\.name) == ["2024", "2025"])
        #expect(tree.folder(at: "/data/library/user/2024")?.hasItems == false)
        #expect(tree.folder(at: "/data/library/user/2025")?.hasItems == true)
        #expect(tree.subfolders(of: "/data/library/user/2024").map(\.name) == ["Home", "Trip"])
    }

    @Test func sortsNamesAsFinderDoes() {
        let tree = FolderTree(paths: ["/p/Day 10", "/p/Day 2", "/p/day 1"])
        #expect(tree.subfolders(of: "/p").map(\.name) == ["day 1", "Day 2", "Day 10"])
    }

    @Test func stopsAtAFolderWithPhotos() {
        let tree = FolderTree(paths: ["/mnt/photos", "/mnt/photos/2020"])
        #expect(tree.rootPath == "/mnt/photos")
        #expect(tree.root.hasItems)
        #expect(tree.root.children == ["/mnt/photos/2020"])
    }

    @Test func handlesSeparateRootsAndTrailingSlashes() {
        let tree = FolderTree(paths: ["/data/upload/a/", "/mnt/photos/b", "relative/c"])
        #expect(tree.rootPath == FolderTree.top)
        #expect(Set(tree.root.children) == ["/data", "/mnt", "relative"])
        #expect(tree.folder(at: "/data/upload/a")?.hasItems == true)
    }

    @Test func emptyList() {
        let tree = FolderTree(paths: [])
        #expect(tree.isEmpty)
        #expect(tree.subfolders(of: tree.rootPath).isEmpty)
    }
}
