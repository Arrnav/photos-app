import CloudCore
import Foundation

extension Client {
    /// Every folder that directly holds photos (`GET /view/folder/unique-paths`).
    public func folderPaths() async throws -> [String] {
        do {
            switch try await getUniqueOriginalPaths() {
            case .ok(let response):
                return try response.body.json
            case .undocumented(let status, let payload):
                throw await APIError.from(statusCode: status, payload: payload, operation: "load folders")
            }
        } catch {
            throw APIError.wrap(error, operation: "Folders")
        }
    }

    /// The photos directly in one folder, by file name (`GET /view/folder`).
    public func folderItems(path: String) async throws -> [RemoteAssetSummary] {
        do {
            switch try await getAssetsByOriginalPath(query: .init(path: path)) {
            case .ok(let response):
                return try response.body.json.map(RemoteAssetSummary.init)
            case .undocumented(let status, let payload):
                throw await APIError.from(statusCode: status, payload: payload, operation: "load the folder")
            }
        } catch {
            throw APIError.wrap(error, operation: "Folder")
        }
    }

    /// The newest Library photo anywhere under a folder: a one-result search on the path prefix,
    /// much lighter for the server than listing the folder.
    public func folderCover(path: String) async throws -> RemoteAssetSummary? {
        var filter = Components.Schemas.SearchFilter()
        filter.originalPath = .init(startsWith: Self.likePattern(path.hasSuffix("/") ? path : path + "/"))
        filter.visibility = .init(eq: .timeline)
        var dto = Components.Schemas.MetadataSearchDto()
        dto.filter = filter
        dto.size = 1
        do {
            switch try await searchAssets(body: .json(dto)) {
            case .ok(let response):
                return try response.body.json.assets.items.first.map(RemoteAssetSummary.init)
            case .undocumented(let status, let payload):
                throw await APIError.from(statusCode: status, payload: payload, operation: "load a folder cover")
            }
        } catch {
            throw APIError.wrap(error, operation: "Folder cover")
        }
    }

    /// The server matches `startsWith` with ILIKE, so `%` and `_` in a folder name must not act as wildcards.
    static func likePattern(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }
}
