import AVFoundation
import Core
import Foundation
import UniformTypeIdentifiers

/// Plays a Cloud video while it downloads. The original comes down in one sequential request
/// (far faster from a small server than the player's own small range requests, and lighter on
/// it), into a temporary file that the player reads as it grows. Data the player wants far
/// ahead of the download (the index at the end of a camera file, or a seek) is fetched on its
/// own, a few MB at a time. Once complete, the file can go into the originals cache.
final class ProgressiveVideoLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
    struct Progress: Sendable {
        let downloaded: Int64
        let total: Int64
        let bytesPerSecond: Double
        let isFinished: Bool
        let failed: Bool
    }

    /// Requests further ahead than this wait for a separate range fetch instead of the download.
    private static let aheadLimit: Int64 = 8 << 20
    private static let sideChunk: Int64 = 4 << 20
    private static let serveChunk: Int64 = 2 << 20
    private static let servePerCall: Int64 = 8 << 20

    let queue = DispatchQueue(label: "ProgressiveVideoLoader")
    let fileURL: URL
    private let source: URL
    private let headers: [String: String]
    private var session: URLSession?
    private var mainTask: URLSessionDataTask?
    private var writer: FileHandle?
    private var reader: FileHandle?
    private var total: Int64 = 0
    private var contiguous: Int64 = 0
    private var contentType: String?
    private var started: Date?
    private var finished = false
    private var failed = false
    private var cancelled = false
    private var pending: [AVAssetResourceLoadingRequest] = []
    private var sideData: [(start: Int64, data: Data)] = []
    private var sideTasks: [Int: (start: Int64, data: Data)] = [:]
    /// Called on the loader's queue whenever more arrives.
    var onProgress: (@Sendable (Progress) -> Void)?

    init(source: URL, headers: [String: String]) {
        self.source = source
        self.headers = headers
        fileURL = FileManager.default.temporaryDirectory.appending(path: "progressive-\(UUID().uuidString)")
        super.init()
    }

    /// The asset to hand to the player (a private URL scheme routes its reads to this loader).
    func makeAsset() -> AVURLAsset {
        let asset = AVURLAsset(url: URL(string: "ethwood-video://cloud/\(fileURL.lastPathComponent)")!)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    func start() {
        queue.async { [self] in
            guard session == nil, !cancelled else { return }
            let delegateQueue = OperationQueue()
            delegateQueue.underlyingQueue = queue
            delegateQueue.maxConcurrentOperationCount = 1
            let configuration = URLSessionConfiguration.default
            configuration.urlCache = nil
            configuration.timeoutIntervalForRequest = 60
            configuration.httpMaximumConnectionsPerHost = 2
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)
            self.session = session
            started = .now
            let task = session.dataTask(with: request(range: nil))
            mainTask = task
            task.resume()
        }
    }

    /// Stops everything; a partial file is deleted. A finished file is left for the caller.
    func cancel() {
        queue.async { [self] in
            cancelled = true
            session?.invalidateAndCancel()
            session = nil
            for loading in pending where !loading.isFinished { loading.finishLoading(with: CancellationError()) }
            pending.removeAll()
            try? writer?.close()
            writer = nil
            try? reader?.close()
            reader = nil
            if !finished { try? FileManager.default.removeItem(at: fileURL) }
        }
    }

    private func request(range: ClosedRange<Int64>?) -> URLRequest {
        var request = URLRequest(url: source)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let range { request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range") }
        return request
    }

    private func report() {
        let elapsed = max(Date.now.timeIntervalSince(started ?? .now), 0.25)
        onProgress?(Progress(downloaded: contiguous, total: total, bytesPerSecond: Double(contiguous) / elapsed, isFinished: finished, failed: failed))
    }

    private static let tracing = ProcessInfo.processInfo.arguments.contains("-VideoFetchSelfTest")
    private let born = Date.now
    private func trace(_ text: @autoclosure () -> String) {
        guard Self.tracing else { return }
        FileHandle.standardError.write(Data(String(format: "VIDEOTEST %6.1f loader: %@\n", Date.now.timeIntervalSince(born), text()).utf8))
    }

    // MARK: Resource loader

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard !cancelled else { return false }
        if let data = loadingRequest.dataRequest {
            trace("request offset \(data.requestedOffset / 1_000_000) MB length \(data.requestsAllDataToEndOfResource ? "to end" : "\(data.requestedLength / 1000) KB") (have \(contiguous / 1_000_000) MB)")
        }
        pending.append(loadingRequest)
        serve()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        if let data = loadingRequest.dataRequest { trace("cancelled at \(data.currentOffset / 1_000_000) MB") }
        pending.removeAll { $0 === loadingRequest }
    }

    /// Answers every waiting read from the downloaded part or a fetched range.
    private func serve() {
        guard total > 0 else { return }
        pending.removeAll { loading in
            if loading.isCancelled || loading.isFinished { return true }
            if let info = loading.contentInformationRequest {
                info.contentType = contentType
                info.contentLength = total
                info.isByteRangeAccessSupported = true
            }
            guard let dataRequest = loading.dataRequest else {
                loading.finishLoading()
                return true
            }
            let end = dataRequest.requestsAllDataToEndOfResource
                ? total : min(total, dataRequest.requestedOffset + Int64(dataRequest.requestedLength))
            // Steady pieces: handing the player everything at once makes it drop most of it and ask again.
            let budgetEnd = dataRequest.currentOffset + Self.servePerCall
            while dataRequest.currentOffset < end, dataRequest.currentOffset < budgetEnd {
                let offset = dataRequest.currentOffset
                if offset < contiguous {
                    let upTo = min(end, contiguous, offset + Self.serveChunk)
                    guard let chunk = read(offset..<upTo) else { break }
                    dataRequest.respond(with: chunk)
                } else if let side = sideData.first(where: { offset >= $0.start && offset < $0.start + Int64($0.data.count) }) {
                    let upTo = min(end, side.start + Int64(side.data.count))
                    dataRequest.respond(with: side.data.subdata(in: Int(offset - side.start)..<Int(upTo - side.start)))
                } else {
                    if offset > contiguous + Self.aheadLimit { fetchAhead(from: offset, to: end) }
                    break
                }
            }
            if dataRequest.currentOffset >= end {
                loading.finishLoading()
                return true
            }
            return false
        }
    }

    private func read(_ range: Range<Int64>) -> Data? {
        if reader == nil { reader = try? FileHandle(forReadingFrom: fileURL) }
        guard let reader else { return nil }
        return autoreleasepool {
            try? reader.seek(toOffset: UInt64(range.lowerBound))
            return try? reader.read(upToCount: Int(range.upperBound - range.lowerBound))
        }
    }

    private func fetchAhead(from offset: Int64, to end: Int64) {
        guard let session else { return }
        let alreadyAsked = sideTasks.values.contains { offset >= $0.start && offset < $0.start + Self.sideChunk }
        guard !alreadyAsked else { return }
        let last = min(end, offset + Self.sideChunk, total) - 1
        guard last >= offset else { return }
        trace("fetching \((last - offset + 1) / 1000) KB ahead at \(offset / 1_000_000) MB")
        let task = session.dataTask(with: request(range: offset...last))
        sideTasks[task.taskIdentifier] = (offset, Data())
        task.resume()
    }

    // MARK: Downloads

    // Session callbacks run on `queue` (the delegate queue's underlying queue), like the loader's.
    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        completionHandler(accept(dataTask, response))
    }

    private func accept(_ task: URLSessionDataTask, _ response: URLResponse) -> URLSession.ResponseDisposition {
        guard let http = response as? HTTPURLResponse else { return .cancel }
        if task === mainTask {
            guard http.statusCode == 200, response.expectedContentLength > 0 else {
                failed = true
                report()
                return .cancel
            }
            total = response.expectedContentLength
            let mime = http.mimeType ?? "video/quicktime"
            contentType = UTType(mimeType: mime)?.identifier ?? UTType.quickTimeMovie.identifier
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            writer = try? FileHandle(forWritingTo: fileURL)
            // Opened now, so reads keep working after the finished file moves into the cache.
            reader = try? FileHandle(forReadingFrom: fileURL)
            serve()
            return .allow
        }
        return http.statusCode == 206 ? .allow : .cancel
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if dataTask === mainTask {
            guard let writer else { return }
            do {
                try writer.write(contentsOf: data)
                contiguous += Int64(data.count)
            } catch {
                failed = true
            }
            serve()
            report()
        } else if var side = sideTasks[dataTask.taskIdentifier] {
            side.data.append(data)
            sideTasks[dataTask.taskIdentifier] = side
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if task === mainTask {
            try? writer?.close()
            writer = nil
            if error == nil, contiguous == total {
                finished = true
                sideData.removeAll()
            } else if !cancelled {
                failed = true
                Log.media.error("Video download stopped: \(error?.localizedDescription ?? "incomplete", privacy: .public)")
            }
            serve()
            report()
        } else if let side = sideTasks.removeValue(forKey: task.taskIdentifier) {
            if error == nil, !side.data.isEmpty { sideData.append(side) }
            serve()
        }
    }
}
