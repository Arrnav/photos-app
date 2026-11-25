import CloudCore
import Persistence
import SwiftUI

/// The server's folders: the tree, each folder's cover and the photos directly in it.
/// Everything is loaded on demand, at most two requests at a time, and kept while
/// Collections is open, so a small server isn't asked for the same thing twice.
@MainActor
@Observable
final class FolderStore {
    private(set) var tree: FolderTree?
    private(set) var loadError: String?
    /// The newest photo under each folder (`nil` value: the folder has none the server will show).
    private(set) var covers: [String: CloudAsset?] = [:]
    /// The photos directly in each folder, oldest first.
    private(set) var items: [String: [CloudAsset]] = [:]
    private(set) var itemErrors: [String: String] = [:]

    @ObservationIgnored private var accountID: String?
    @ObservationIgnored private var pending: Set<String> = []
    @ObservationIgnored private let gate = RequestGate(limit: 2)

    func loadTree(_ session: LibrarySession, force: Bool = false) async {
        resetIfAccountChanged(session)
        guard force || tree == nil else { return }
        do {
            let paths = try await session.connected().folderPaths()
            tree = FolderTree(paths: paths)
            loadError = nil
        } catch {
            loadError = (error as? CloudError)?.message ?? error.localizedDescription
        }
    }

    func requestCover(_ path: String, _ session: LibrarySession) async {
        guard covers[path] == nil, pending.insert("cover:" + path).inserted else { return }
        defer { pending.remove("cover:" + path) }
        await gate.enter()
        defer { Task { await gate.leave() } }
        let cover = try? await session.connected().folderCover(path: path)
        covers[path] = .some(cover)
    }

    func requestItems(_ path: String, _ session: LibrarySession, force: Bool = false) async {
        guard force || items[path] == nil, pending.insert("items:" + path).inserted else { return }
        defer { pending.remove("items:" + path) }
        await gate.enter()
        defer { Task { await gate.leave() } }
        do {
            let assets = try await session.connected().folderItems(path: path)
            items[path] = assets.sorted { $0.localDateTime < $1.localDateTime }
            itemErrors[path] = nil
        } catch {
            itemErrors[path] = (error as? CloudError)?.message ?? error.localizedDescription
        }
    }

    private func resetIfAccountChanged(_ session: LibrarySession) {
        let id = session.account.userID
        guard accountID != id else { return }
        accountID = id
        tree = nil
        loadError = nil
        covers = [:]
        items = [:]
        itemErrors = [:]
    }
}

/// Lets a fixed number of requests run at once; the rest wait their turn.
actor RequestGate {
    private let limit: Int
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    func enter() async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func leave() {
        if waiting.isEmpty {
            running -= 1
        } else {
            waiting.removeFirst().resume()
        }
    }
}

/// A folder's subfolders as cards, like albums: a folder with subfolders shows four of their
/// covers in a 2×2 grid, a folder with only photos shows one cover. A folder that holds photos
/// and subfolders starts with a "This Folder" card for its own photos.
struct FoldersScreen: View {
    /// `nil` for the top of the tree.
    let path: String?
    let session: LibrarySession
    let store: FolderStore

    var body: some View {
        Group {
            if let tree = store.tree {
                let folder = tree.folder(at: path ?? tree.rootPath) ?? tree.root
                if tree.isEmpty {
                    ContentUnavailableView("No Folders", systemImage: "folder",
                                           description: Text("Folders appear here for photos in your Library on the Cloud server."))
                } else if folder.children.isEmpty {
                    FolderPhotosScreen(path: folder.path, session: session, store: store)
                } else {
                    grid(folder, tree)
                }
            } else if let error = store.loadError {
                ContentUnavailableView {
                    Label("Couldn’t Load Folders", systemImage: "exclamationmark.icloud")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await store.loadTree(session, force: true) } }
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.large)
        .task { await store.loadTree(session) }
    }

    private var title: String {
        guard let path, let folder = store.tree?.folder(at: path), path != store.tree?.rootPath else {
            return String(localized: "Folders")
        }
        return folder.name
    }

    private func grid(_ folder: FolderTree.Folder, _ tree: FolderTree) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], alignment: .leading, spacing: 18) {
                if folder.hasItems {
                    NavigationLink(value: CollectionRoute.folderPhotos(path: folder.path)) {
                        FolderCard(folder: folder, title: String(localized: "This Folder"), ownPhotosOnly: true, tree: tree, session: session, store: store)
                    }
                    .buttonStyle(.plain)
                }
                ForEach(tree.subfolders(of: folder.path)) { child in
                    NavigationLink(value: CollectionRoute.folder(path: child.path)) {
                        FolderCard(folder: child, title: child.name, ownPhotosOnly: false, tree: tree, session: session, store: store)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
        .refreshable { await store.loadTree(session, force: true) }
    }
}

/// One folder card: a square cover, the name, and what it holds.
private struct FolderCard: View {
    let folder: FolderTree.Folder
    let title: String
    /// The "This Folder" card: only the photos directly in the folder.
    let ownPhotosOnly: Bool
    let tree: FolderTree
    let session: LibrarySession
    let store: FolderStore

    private var showsMosaic: Bool { !ownPhotosOnly && !folder.children.isEmpty }
    private var mosaicPaths: [String] { Array(folder.children.prefix(4)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay { showsMosaic ? AnyView(mosaic) : AnyView(single) }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
            Text(summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
        }
        .task(id: folder.path) { await load() }
        .accessibilityElement(children: .combine)
    }

    private var single: some View {
        cover(ownPhotosOnly || folder.children.isEmpty ? store.items[folder.path]?.last : store.covers[folder.path] ?? nil)
    }

    private var mosaic: some View {
        Grid(horizontalSpacing: 2, verticalSpacing: 2) {
            GridRow {
                tile(0)
                tile(1)
            }
            GridRow {
                tile(2)
                tile(3)
            }
        }
    }

    private func tile(_ index: Int) -> some View {
        let asset = index < mosaicPaths.count ? store.covers[mosaicPaths[index]] ?? nil : nil
        return Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay { cover(asset, pixelSize: 300) }
            .clipped()
    }

    @ViewBuilder
    private func cover(_ asset: CloudAsset?, pixelSize: Int = 600) -> some View {
        if let asset {
            PipelineImage(assetID: asset.id, thumbhash: asset.thumbhash, pipeline: session.pipeline, pixelSize: pixelSize)
        } else {
            Color(.secondarySystemBackground)
                .overlay {
                    if !showsMosaic { Image(systemName: "folder").font(.title).foregroundStyle(.tertiary) }
                }
        }
    }

    private var summary: String {
        var parts: [String] = []
        if !ownPhotosOnly, !folder.children.isEmpty {
            let count = folder.children.count
            parts.append(count == 1 ? String(localized: "1 Folder") : String(localized: "\(count.formatted()) Folders"))
        }
        if ownPhotosOnly || folder.children.isEmpty || folder.hasItems, let count = store.items[folder.path]?.count {
            parts.append(count == 1 ? String(localized: "1 Item") : String(localized: "\(count.formatted()) Items"))
        }
        return parts.isEmpty ? " " : parts.joined(separator: " · ")
    }

    /// Folders with subfolders ask for four small covers; a folder's own photos are listed
    /// (that gives the count, and the list is ready when the folder opens).
    private func load() async {
        if showsMosaic {
            await withTaskGroup(of: Void.self) { group in
                for path in mosaicPaths {
                    group.addTask { await store.requestCover(path, session) }
                }
            }
        }
        if ownPhotosOnly || folder.hasItems {
            await store.requestItems(folder.path, session)
        }
    }
}

/// The photos directly in one folder, in the usual photo grid.
struct FolderPhotosScreen: View {
    let path: String
    let session: LibrarySession
    let store: FolderStore

    var body: some View {
        let assets = store.items[path]
        CollectionGridScreen(
            title: store.tree?.folder(at: path)?.name ?? (path as NSString).lastPathComponent,
            items: (assets ?? []).map(TimelineItem.init),
            session: session,
            isLoading: assets == nil && store.itemErrors[path] == nil,
            emptyMessage: store.itemErrors[path]
        )
        .task { await store.requestItems(path, session) }
        .refreshable { await store.requestItems(path, session, force: true) }
    }
}
