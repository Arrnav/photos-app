import CloudCore
import MediaCache
import SwiftUI

/// How album lists are ordered (Albums and Add to Album share the choice).
enum AlbumSort: String, CaseIterable, Identifiable {
    case recent, name

    var id: Self { self }

    var title: String {
        switch self {
        case .recent: String(localized: "Most Recent")
        case .name: String(localized: "Name")
        }
    }

    static let storageKey = "albums.sort"

    func sorted(_ albums: [CloudAlbum]) -> [CloudAlbum] {
        switch self {
        case .recent: albums.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
        case .name: albums.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }
}

/// Album search by name, as typed (ignores case and accents; every word must match).
enum AlbumSearch {
    static func filter(_ albums: [CloudAlbum], _ query: String) -> [CloudAlbum] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return albums }
        return albums.filter { album in
            words.allSatisfy { album.name.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }
}

/// An album card that fills its grid cell: the cover, with the name over its bottom.
struct AlbumGridCard: View {
    let album: CloudAlbum
    let pipeline: RemoteImagePipeline

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    AlbumCard(album: album, pipeline: pipeline, size: proxy.size.width, thumbhash: nil)
                }
            }
    }
}

/// Collections › Albums ›: an inline title, + and ··· at the top right, Personal | Shared
/// under the bar, and two columns of cards with the name over the cover. Finding an album
/// by name is the Search tab's job, as in the reference (no search field here).
struct AlbumsScreen: View {
    @State var shared: Bool
    let session: LibrarySession
    let collections: CollectionsModel
    @State private var creating = false
    @AppStorage(AlbumSort.storageKey) private var sort = AlbumSort.recent

    var body: some View {
        let albums = sort.sorted((shared ? collections.sharedAlbums : collections.albums) ?? [])
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 14) {
                ForEach(albums) { album in
                    NavigationLink(value: CollectionRoute.album(album)) {
                        AlbumGridCard(album: album, pipeline: session.pipeline)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 20)
        }
        .overlay {
            if (shared ? collections.sharedAlbums : collections.albums)?.isEmpty == true {
                ContentUnavailableView(shared ? "No Shared Albums" : "No Albums", systemImage: "rectangle.stack",
                                       description: Text(shared ? "Shared albums you make or are invited to appear here." : "Tap + to make an album."))
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            Picker("Albums", selection: $shared) {
                Text("Personal").tag(false)
                Text("Shared").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        }
        .navigationTitle("Albums")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { creating = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel(shared ? "New Shared Album" : "New Album")
                Menu {
                    Picker("Sort By", selection: $sort) {
                        ForEach(AlbumSort.allCases) { Text($0.title).tag($0) }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("More")
            }
        }
        .sheet(isPresented: $creating) {
            NewAlbumView(session: session, shared: shared, assetIDs: []) { _ in
                Task { await collections.load(from: session, force: true) }
            }
        }
        .refreshable { await collections.load(from: session, force: true) }
        .task { await collections.load(from: session) }
    }
}
