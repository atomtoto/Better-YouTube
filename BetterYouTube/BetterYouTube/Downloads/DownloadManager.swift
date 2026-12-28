import Combine
import Foundation
import Network
#if os(iOS)
import UIKit
#endif

/// What the connection means for a download, read off the system's own account of it.
enum DownloadNetwork: Sendable, Equatable {
    /// The system hasn't said yet.
    case unknown
    case offline
    /// Cellular, or a phone's hotspot: what *Wi-Fi Only* keeps downloads off.
    case metered
    case unmetered

    init(_ path: NWPath) {
        if path.status == .unsatisfied {
            self = .offline
        } else if path.isExpensive || path.usesInterfaceType(.cellular) {
            self = .metered
        } else {
            self = .unmetered
        }
    }

    func allowsDownloads(wifiOnly: Bool) -> Bool {
        switch self {
        case .unmetered: return true
        case .metered, .unknown: return !wifiOnly
        case .offline: return false
        }
    }
}

/// A download that stopped, to be said wherever the app happens to be — see `DownloadFailureAlert`.
struct DownloadFailure: Equatable, Sendable {
    /// The video to try again, or nil when nothing could be started at all.
    var videoID: String?
    var title: String?
    var message: String
}

/// Local and server downloads share the same background transfer queue. Split local streams
/// are downloaded in sequence, persisted between stages, then muxed by AVFoundation.
@MainActor
final class DownloadManager: ObservableObject {
    static let shared = DownloadManager()
    @Published private(set) var progress: [String: Double] = [:]
    /// The last download that stopped, until it has been read.
    @Published var failure: DownloadFailure?
    @Published private(set) var network: DownloadNetwork = .unknown

    #if os(iOS)
    var backgroundCompletionHandler: (() -> Void)?
    private var backgroundWork: [String: UIBackgroundTaskIdentifier] = [:]
    private var foregroundObserver: NSObjectProtocol?
    #endif
    private var pathMonitor: NWPathMonitor?
    private var settingsObserver: AnyCancellable?

    private static let maxConcurrent = 2
    private let chunkSize: Int64
    private static let freeSpaceFloor: Int64 = 500_000_000
    private let store: DownloadStore
    private let resolve: @Sendable (Video, DownloadQuality, DownloadSourceSnapshot) async throws -> ResolvedMedia
    private var session: URLSession!
    private let sessionDelegate: DownloadSessionDelegate
    private var tasks: [String: URLSessionDownloadTask] = [:]
    private var work: [String: Task<Void, Never>] = [:]
    /// A removed/re-added video is a new attempt; late callbacks may never mutate it.
    private var generations: [String: UUID] = [:]
    private var retries: [String: Int] = [:]
    private var restoring = true

    /// `chunkSize` is as much as YouTube serves in one go before it slows a transfer down. It is
    /// worth asking for all of it: with the app away, iOS has to wake it for every piece.
    ///
    /// `network` stands in for the connection in a test; left out, the real one is followed.
    init(
        store: DownloadStore? = nil,
        configuration: URLSessionConfiguration = .background(withIdentifier: "com.atomtoto.BetterYouTube.downloads"),
        chunkSize: Int64 = 10 * 1024 * 1024,
        network: DownloadNetwork? = nil,
        resolve: @escaping @Sendable (Video, DownloadQuality, DownloadSourceSnapshot) async throws -> ResolvedMedia = {
            try await DownloadResolver.shared.resolve(video: $0, quality: $1, source: $2)
        }
    ) {
        self.chunkSize = max(1, chunkSize)
        let store = store ?? .shared
        self.store = store
        self.resolve = resolve
        sessionDelegate = DownloadSessionDelegate(staging: store.paths.staging)
        #if os(iOS)
        configuration.sessionSendsLaunchEvents = true
        #endif
        configuration.isDiscretionary = false
        configuration.waitsForConnectivity = true
        configuration.timeoutIntervalForResource = 7 * 24 * 60 * 60
        configuration.allowsCellularAccess = true
        session = URLSession(configuration: configuration, delegate: sessionDelegate, delegateQueue: nil)
        sessionDelegate.manager = self
        if let network { self.network = network } else { watchNetwork() }
        settingsObserver = DownloadSettings.shared.$wifiOnly.dropFirst().sink { [weak self] _ in
            // Announced before it is in place, so it is read a moment later.
            Task { @MainActor in
                guard let self else { return }
                self.wifiOnlyChanged()
            }
        }
        #if os(iOS)
        // What ran out of time while the app was away goes on now that it is back.
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pump() }
        }
        #endif
        adoptTasksFromPreviousLaunch()
    }

    // Isolated, so it runs on the main actor with the observers it removes.
    isolated deinit {
        pathMonitor?.cancel()
        #if os(iOS)
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        #endif
    }

    // MARK: - The connection

    private var networkAllowsDownloads: Bool {
        network.allowsDownloads(wifiOnly: DownloadSettings.shared.wifiOnly)
    }

    /// What downloads are waiting for when it is the connection that holds them, or nil.
    var networkHold: String? {
        guard !networkAllowsDownloads else { return nil }
        return network == .offline
            ? String(localized: "Waiting for a connection…")
            : String(localized: "Waiting for Wi-Fi…")
    }

    private func watchNetwork() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let network = DownloadNetwork(path)
            Task { @MainActor in
                guard let self else { return }
                self.networkChanged(to: network)
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.atomtoto.BetterYouTube.download-path"))
        pathMonitor = monitor
    }

    func networkChanged(to network: DownloadNetwork) {
        guard self.network != network else { return }
        self.network = network
        pump()
    }

    /// A transfer keeps the rule it was started under for as long as it lasts, so one under way
    /// starts again under the new one, from the last piece it finished. A server's file comes in
    /// one piece: it is left to finish rather than fetched twice.
    private func wifiOnlyChanged() {
        let wifiOnly = DownloadSettings.shared.wifiOnly
        for id in Array(tasks.keys) {
            guard let record = store.record(for: id), let transfer = record.transfer,
                  transfer.wifiOnly != wifiOnly,
                  transfer.usesByteRanges == true || record.receivedBytes == 0 else { continue }
            requeue(id)
        }
        pump()
    }

    func isDownloading(_ videoId: String) -> Bool { store.state(for: videoId)?.isActive == true }

    func download(_ video: Video) {
        guard store.record(for: video.id) == nil else { return }
        guard DownloadSettings.shared.isConfigured else {
            failure = DownloadFailure(message: DownloadError.notConfigured.localizedDescription)
            return
        }
        store.upsert(DownloadRecord(video: video, quality: DownloadSettings.shared.quality))
        DemoMode.shared.noteDownload(video.id)
        Task { await store.cachePoster(for: video) }
        pump()
    }

    /// Explicit retry: the service is asked where the media is again, and the bytes already
    /// fetched are kept.
    ///
    /// The links the service hands out are short-lived, so a download that failed is usually
    /// one whose link had expired. Throwing the bytes away with it would mean fetching the
    /// whole file again for the sake of the last minute of it.
    func retry(_ videoId: String) {
        guard let record = store.record(for: videoId), !record.state.isActive else { return }
        retries[videoId] = nil
        store.update(videoId) {
            $0.state = .queued
            $0.receivedBytes = record.transfer?.offset ?? 0
            $0.totalBytes = record.transfer?.currentByteCount ?? 0
        }
        pump()
    }

    func pause(_ videoId: String) {
        guard store.state(for: videoId)?.isActive == true else { return }
        work.removeValue(forKey: videoId)?.cancel()
        endBackgroundWork(videoId)
        let generation = UUID()
        generations[videoId] = generation
        store.update(videoId) { $0.state = .paused }
        progress[videoId] = nil
        if let task = tasks.removeValue(forKey: videoId) {
            if store.record(for: videoId)?.transfer?.usesByteRanges == true {
                // Completed chunks are durable; restart just the current chunk on Resume.
                task.cancel()
                pump()
                return
            }
            task.cancel { [weak self] data in
                Task { @MainActor in
                    guard let self, self.generations[videoId] == generation,
                          self.store.state(for: videoId) == .paused, let data else { return }
                    self.saveResumeData(data, videoId: videoId)
                }
            }
        }
        pump()
    }

    func resume(_ videoId: String) {
        guard let record = store.record(for: videoId), !record.state.isActive, !record.isReady else { return }
        store.update(videoId) { $0.state = .queued }
        pump()
    }

    func remove(_ videoId: String) {
        stop(videoId)
        store.remove(videoId)
        pump()
    }

    func removeAll() {
        for id in store.records.map(\.id) { stop(id) }
        store.removeAll()
    }

    private func stop(_ id: String) {
        generations[id] = UUID()
        work.removeValue(forKey: id)?.cancel()
        tasks.removeValue(forKey: id)?.cancel()
        retries[id] = nil
        progress[id] = nil
        endBackgroundWork(id)
    }

    /// Back in the queue rather than paused: nobody asked for it to stop, and it goes on by itself.
    private func requeue(_ id: String) {
        generations[id] = UUID()
        work.removeValue(forKey: id)?.cancel()
        tasks.removeValue(forKey: id)?.cancel()
        progress[id] = nil
        endBackgroundWork(id)
        store.update(id) { $0.state = .queued }
    }

    private var busyCount: Int { tasks.count + work.count }

    private func pump() {
        guard !restoring else { return }
        for record in store.records.filter({ $0.state == .queued }).sorted(by: { $0.addedAt < $1.addedAt }) {
            guard busyCount < Self.maxConcurrent else { break }
            guard tasks[record.id] == nil, work[record.id] == nil else { continue }
            start(record)
        }
    }

    private func start(_ record: DownloadRecord) {
        let id = record.id
        let generation = UUID()
        generations[id] = generation
        let videoFile = store.paths.componentURL(for: id, audio: false)
        let audioFile = store.paths.componentURL(for: id, audio: true)
        if let transfer = record.transfer, transfer.usesByteRanges == true,
           let offset = transfer.offset, let total = transfer.currentByteCount,
           offset >= 0, offset <= total {
            let component = store.paths.componentURL(for: id, audio: transfer.downloadingAudio)
            let size = Self.size(of: component)
            if size >= offset {
                // A crash between writing a chunk and saving its offset leaves the file
                // longer than the offset. The extra bytes are cut back: they belong to a
                // chunk the app never counted.
                if size > total { truncate(component, to: total) }
                if offset == total {
                    componentFinished(id, generation: generation)
                } else if networkAllowsDownloads {
                    // The link the service gave is short-lived, and a download that comes
                    // back to life tomorrow finds a dead one. A fresh link is asked for, and
                    // the bytes already on the disk are kept.
                    resolveAndBegin(id, generation: generation, record: record, resuming: true)
                }
                return
            }
        }
        if record.transfer?.usesByteRanges != true, record.transfer?.audioURL != nil,
           FileManager.default.fileExists(atPath: videoFile.path),
           FileManager.default.fileExists(atPath: audioFile.path) {
            assemble(id, generation: generation)
            return
        }
        // What is left needs the connection. Without one it may use, the download stays in the
        // queue, and the connection coming back starts it — see `networkChanged`.
        guard networkAllowsDownloads else { return }
        if let data = try? Data(contentsOf: store.paths.resumeDataURL(for: id)), !data.isEmpty {
            try? FileManager.default.removeItem(at: store.paths.resumeDataURL(for: id))
            launch(session.downloadTask(withResumeData: data), for: id)
            return
        }

        resolveAndBegin(id, generation: generation, record: record, resuming: false)
    }

    /// Asks the service where the media is, and starts fetching it.
    ///
    /// `resuming` says the bytes already on the disk are still good: the transfer's offset
    /// and the partial file are kept, and only what is missing is fetched. The link the
    /// service gave last time is never reused — those links are short-lived, and a download
    /// that comes back to life tomorrow would find a dead one.
    private func resolveAndBegin(_ id: String, generation: UUID, record: DownloadRecord, resuming: Bool) {
        store.update(id) { $0.state = .resolving }
        let source = DownloadSettings.shared.snapshot
        let resolver = resolve
        beginBackgroundWork(id)
        work[id] = Task { [weak self] in
            do {
                let media = try await resolver(record.video, record.quality, source)
                try Task.checkCancellation()
                guard let self, self.generations[id] == generation else { return }
                self.work[id] = nil
                self.endBackgroundWork(id)
                let transfer = self.store.record(for: id)?.transfer
                if resuming, let transfer, transfer.usesByteRanges == true {
                    // The media may be another file: if it weighs another amount, or no
                    // longer comes in two tracks, the bytes on the disk belong to something
                    // else, and the transfer starts over.
                    let expected = transfer.downloadingAudio ? media.audioByteCount : media.byteCount
                    let stillTwoTracks = !transfer.downloadingAudio || media.audioURL != nil
                    let sameSize = expected == nil || transfer.currentByteCount == nil
                        || expected == transfer.currentByteCount
                    if !stillTwoTracks || !sameSize {
                        self.resetTransfer(id, media: media, source: source)
                        self.beginTransfer(id, url: media.url, byteCount: media.byteCount, wifiOnly: source.wifiOnly)
                        return
                    }
                    // The link for the track being fetched, and for the one that comes after
                    // it: both are short-lived, and both are asked for again.
                    let url = transfer.downloadingAudio ? (media.audioURL ?? media.url) : media.url
                    self.store.update(id) { entry in
                        entry.mediaURL = media.url
                        entry.transfer?.wifiOnly = source.wifiOnly
                        if let audioURL = media.audioURL { entry.transfer?.audioURL = audioURL }
                    }
                    let remaining = max(0, (transfer.currentByteCount ?? 0) - (transfer.offset ?? 0))
                    self.beginTransfer(id, url: url, byteCount: remaining, wifiOnly: source.wifiOnly)
                    return
                }
                self.resetTransfer(id, media: media, source: source)
                self.beginTransfer(id, url: media.url, byteCount: media.byteCount, wifiOnly: source.wifiOnly)
            } catch {
                guard let self, self.generations[id] == generation else { return }
                guard self.networkAllowsDownloads else {
                    // The connection went in the middle of it, which is no reason to give up.
                    self.requeue(id)
                    self.pump()
                    return
                }
                self.fail(id, error: error)
            }
        }
    }

    /// Puts the record back to the start of a transfer: nothing fetched, nothing on the disk.
    private func resetTransfer(_ id: String, media: ResolvedMedia, source: DownloadSourceSnapshot) {
        clearPartialFiles(id)
        store.update(id) {
            $0.transfer = DownloadTransfer(audioURL: media.audioURL, wifiOnly: source.wifiOnly,
                                           usesByteRanges: media.usesByteRanges,
                                           videoByteCount: media.byteCount, audioByteCount: media.audioByteCount,
                                           offset: media.usesByteRanges ? 0 : nil)
            $0.mediaURL = media.url
            $0.receivedBytes = 0
            $0.totalBytes = 0
        }
    }

    /// Cuts a partial file back to the length the transfer says it should be.
    private func truncate(_ url: URL, to size: Int64) {
        guard Self.size(of: url) > size else { return }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        try? handle.truncate(atOffset: UInt64(size))
    }

    private func beginTransfer(_ id: String, url: URL, byteCount: Int64? = nil, wifiOnly: Bool) {
        guard store.record(for: id) != nil else { pump(); return }
        if let size = byteCount, let error = spaceProblem(for: size) { fail(id, error: error); return }
        var request = URLRequest(url: url)
        request.allowsCellularAccess = !wifiOnly
        request.allowsExpensiveNetworkAccess = !wifiOnly
        request.timeoutInterval = 60
        let transfer = store.record(for: id)?.transfer
        if transfer?.usesByteRanges == true, let total = transfer?.currentByteCount {
            let start = transfer?.offset ?? 0
            guard start < total else { fail(id, error: DownloadError.noMedia); return }
            let end = start + min(chunkSize, total - start) - 1
            request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        }
        store.update(id) {
            $0.mediaURL = url
            $0.receivedBytes = transfer?.offset ?? 0
            $0.totalBytes = transfer?.usesByteRanges == true ? (transfer?.currentByteCount ?? 0) : (byteCount ?? 0)
        }
        launch(session.downloadTask(with: request), for: id)
    }

    private func launch(_ task: URLSessionDownloadTask, for id: String) {
        task.taskDescription = id
        tasks[id] = task
        store.update(id) { $0.state = .downloading }
        progress[id] = store.record(for: id)?.fraction ?? 0
        task.resume()
    }

    private func accepts(_ task: URLSessionTask) -> String? {
        guard let id = task.taskDescription, store.record(for: id) != nil else { return nil }
        // A background event may arrive before getTasksWithCompletionHandler at launch.
        if restoring, generations[id] == nil, tasks[id] == nil, let download = task as? URLSessionDownloadTask {
            tasks[id] = download
            generations[id] = UUID()
        }
        guard tasks[id]?.taskIdentifier == task.taskIdentifier else { return nil }
        return id
    }

    fileprivate func report(task: URLSessionDownloadTask, received: Int64, expected: Int64) {
        guard let id = accepts(task), let record = store.record(for: id) else { return }
        let offset = record.transfer?.usesByteRanges == true ? (record.transfer?.offset ?? 0) : 0
        let total = record.transfer?.usesByteRanges == true ? (record.transfer?.currentByteCount ?? expected) : expected
        if total > 0 {
            let fraction = min(1, max(0, Double(offset + received) / Double(total)))
            progress[id] = record.transfer?.audioURL == nil ? fraction
                : (record.transfer?.downloadingAudio == true ? 0.8 + fraction * 0.15 : fraction * 0.8)
        }
        guard total != record.totalBytes || offset + received - record.receivedBytes > 1_000_000 else { return }
        // The existing partial video is included in bytesOnDisk while the audio arrives.
        if let error = spaceProblem(for: max(received, expected), remaining: max(0, expected - received)) {
            task.cancel()
            fail(id, error: error)
            return
        }
        store.update(id) {
            $0.receivedBytes = offset + received
            if total > 0 { $0.totalBytes = total }
        }
    }

    fileprivate func finish(task: URLSessionDownloadTask, staged: URL, byteCount: Int64) {
        guard let id = accepts(task), let record = store.record(for: id) else {
            try? FileManager.default.removeItem(at: staged)
            return
        }
        tasks[id] = nil
        let generation = generations[id] ?? UUID()
        generations[id] = generation
        do {
            // A download with no progress callback still has to respect the quota.
            store.invalidateSize()
            if let error = spaceProblem(for: byteCount, remaining: 0, excludingOnDisk: byteCount) { throw error }
            if let transfer = record.transfer, transfer.usesByteRanges == true {
                defer { try? FileManager.default.removeItem(at: staged) }
                try appendChunk(id, transfer: transfer, response: task.response, staged: staged, byteCount: byteCount)
                // A long download meets more than a couple of hiccups: each piece starts afresh.
                retries[id] = nil
                componentFinished(id, generation: generation)
            } else if let transfer = record.transfer, let audioURL = transfer.audioURL {
                let destination = store.paths.componentURL(for: id, audio: transfer.downloadingAudio)
                try FileManager.default.createDirectory(at: store.paths.folder(for: id), withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: staged, to: destination)
                store.invalidateSize()
                if transfer.downloadingAudio {
                    assemble(id, generation: generation)
                } else {
                    store.update(id) { $0.transfer?.downloadingAudio = true }
                    beginTransfer(id, url: audioURL, wifiOnly: transfer.wifiOnly)
                }
            } else {
                validateAndInstall(id, staged: staged, byteCount: byteCount, generation: generation)
            }
        } catch {
            try? FileManager.default.removeItem(at: staged)
            fail(id, error: error)
        }
    }

    private func appendChunk(_ id: String, transfer: DownloadTransfer, response: URLResponse?, staged: URL, byteCount: Int64) throws {
        let offset = transfer.offset ?? 0
        guard let total = transfer.currentByteCount,
              let http = response as? HTTPURLResponse, http.statusCode == 206,
              let range = MediaByteRange(header: http.value(forHTTPHeaderField: "Content-Range")),
              // As long as it says, whatever length was asked for: an earlier version of the app
              // may have started this piece, and asked for less.
              range.start == offset, range.total == total,
              byteCount == range.end - range.start + 1 else {
            throw DownloadError.service(String(localized: "The media server returned an incomplete or unexpected byte range. Retry the download."))
        }
        let destination = store.paths.componentURL(for: id, audio: transfer.downloadingAudio)
        try FileManager.default.createDirectory(at: store.paths.folder(for: id), withIntermediateDirectories: true)
        if offset == 0 {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: staged, to: destination)
        } else {
            let output = try FileHandle(forWritingTo: destination)
            defer { try? output.close() }
            // A crash between appending a chunk and persisting its offset is safe to replay.
            try output.truncate(atOffset: UInt64(offset))
            try output.seek(toOffset: UInt64(offset))
            let input = try FileHandle(forReadingFrom: staged)
            defer { try? input.close() }
            while let data = try input.read(upToCount: 256 * 1024), !data.isEmpty {
                try output.write(contentsOf: data)
            }
            try output.synchronize()
        }
        store.invalidateSize()
        store.update(id) {
            $0.transfer?.offset = range.end + 1
            $0.receivedBytes = range.end + 1
            $0.totalBytes = total
        }
    }

    private func componentFinished(_ id: String, generation: UUID) {
        guard let record = store.record(for: id), let transfer = record.transfer,
              let total = transfer.currentByteCount, let offset = transfer.offset else { return }
        if offset < total {
            guard let url = record.mediaURL else { fail(id, error: DownloadError.noMedia); return }
            beginTransfer(id, url: url, wifiOnly: transfer.wifiOnly)
        } else if let audioURL = transfer.audioURL, !transfer.downloadingAudio {
            store.update(id) { $0.transfer?.downloadingAudio = true; $0.transfer?.offset = 0 }
            beginTransfer(id, url: audioURL, wifiOnly: transfer.wifiOnly)
        } else if transfer.audioURL != nil {
            assemble(id, generation: generation)
        } else {
            validateAndInstall(id, staged: store.paths.componentURL(for: id, audio: false), byteCount: total, generation: generation)
        }
    }

    private func assemble(_ id: String, generation: UUID) {
        let video = store.paths.componentURL(for: id, audio: false)
        let audio = store.paths.componentURL(for: id, audio: true)
        let bytes = Self.size(of: video) + Self.size(of: audio)
        // Both inputs and output coexist until the atomic install completes.
        if let error = spaceProblem(for: bytes) { fail(id, error: error); return }
        let output = store.paths.staging.appendingPathComponent("\(UUID().uuidString).mp4")
        store.update(id) { $0.state = .processing }
        progress[id] = 0.95
        beginBackgroundWork(id)
        work[id] = Task { [weak self] in
            defer { try? FileManager.default.removeItem(at: output) }
            do {
                try await DownloadMediaAssembler.merge(video: video, audio: audio, output: output)
                try Task.checkCancellation()
                guard let self, self.generations[id] == generation else { return }
                try self.install(id, staged: output, byteCount: Self.size(of: output))
            } catch {
                guard let self, self.generations[id] == generation else { return }
                self.fail(id, error: error)
            }
        }
    }

    private func validateAndInstall(_ id: String, staged: URL, byteCount: Int64, generation: UUID) {
        store.update(id) { $0.state = .processing }
        beginBackgroundWork(id)
        work[id] = Task { [weak self] in
            defer { try? FileManager.default.removeItem(at: staged) }
            do {
                try await DownloadMediaAssembler.validate(staged)
                try Task.checkCancellation()
                guard let self, self.generations[id] == generation else { return }
                try self.install(id, staged: staged, byteCount: byteCount)
            } catch {
                guard let self, self.generations[id] == generation else { return }
                self.fail(id, error: error)
            }
        }
    }

    private func install(_ id: String, staged: URL, byteCount: Int64) throws {
        try store.install(id, from: staged, byteCount: byteCount)
        clearPartialFiles(id)
        work[id] = nil
        progress[id] = nil
        retries[id] = nil
        endBackgroundWork(id)
        pump()
    }

    fileprivate func complete(task: URLSessionTask, error: Error?) {
        // Successful completion follows finish, which may already have started the next stage.
        guard let error, let id = accepts(task) else { return }
        // Stopped by hand just before the app went away, and only heard of at the next launch.
        guard store.state(for: id) != .paused else {
            tasks[id] = nil
            return
        }
        if store.record(for: id)?.transfer?.usesByteRanges != true,
           let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            saveResumeData(data, videoId: id)
        }
        let reason = error as NSError
        // This manager lets go of a task before cancelling it, so a cancellation heard of here is
        // the system's: the app was swiped away, or iOS stopped its background transfers.
        let transient = reason.domain == NSURLErrorDomain && [
            NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet,
            NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed, NSURLErrorResourceUnavailable,
            NSURLErrorCancelled, NSURLErrorBackgroundSessionWasDisconnected
        ].contains(reason.code)
        let attempt = retries[id] ?? 0
        if transient, !networkAllowsDownloads {
            requeue(id)
            pump()
        } else if transient || linkHasExpired(id, error: error), attempt < 2 {
            tasks[id] = nil
            retries[id] = attempt + 1
            let generation = generations[id]
            work[id] = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(attempt == 0 ? 2 : 6)) } catch { return }
                guard let self, self.generations[id] == generation else { return }
                self.work[id] = nil
                self.store.update(id) { $0.state = .queued }
                self.pump()
            }
        } else {
            fail(id, error: error)
        }
    }

    /// A link that was giving the video and no longer does: they only last a few hours, and a
    /// download can wait longer than that for its next piece. A new one is asked for, and what is
    /// already here is kept.
    private func linkHasExpired(_ id: String, error: Error) -> Bool {
        guard case .http(let code)? = error as? DownloadError, [403, 404, 410].contains(code),
              let transfer = store.record(for: id)?.transfer, transfer.usesByteRanges == true else { return false }
        return transfer.downloadingAudio || (transfer.offset ?? 0) > 0
    }

    private func fail(_ id: String, error: Error) {
        tasks[id] = nil
        work[id] = nil
        progress[id] = nil
        endBackgroundWork(id)
        let message = error.localizedDescription
        if let video = store.update(id, { $0.state = .failed(message) })?.video {
            failure = DownloadFailure(videoID: video.id, title: video.title, message: message)
            if Platform.isInBackground {
                Task { await NotificationService.shared.postDownloadFailure(of: video, message: message) }
            }
        }
        pump()
    }

    private func clearPartialFiles(_ id: String) {
        for url in [store.paths.resumeDataURL(for: id), store.paths.componentURL(for: id, audio: false), store.paths.componentURL(for: id, audio: true)] {
            try? FileManager.default.removeItem(at: url)
        }
        store.invalidateSize()
    }

    private func saveResumeData(_ data: Data, videoId: String) {
        guard !data.isEmpty else { return }
        try? FileManager.default.createDirectory(at: store.paths.folder(for: videoId), withIntermediateDirectories: true)
        try? data.write(to: store.paths.resumeDataURL(for: videoId), options: .atomic)
    }

    private static func size(of url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    private func spaceProblem(for bytes: Int64, remaining: Int64? = nil, excludingOnDisk: Int64 = 0) -> DownloadError? {
        let free = try? store.paths.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        if let free, (remaining ?? bytes) + Self.freeSpaceFloor > free { return .noSpace }
        if let limit = DownloadSettings.shared.storageLimitBytes, store.bytesOnDisk() - excludingOnDisk + bytes > limit {
            return .overStorageLimit(String(localized: "This would exceed the Downloads storage limit. Raise it in Settings or remove a download. Assembling separate tracks also needs temporary space."))
        }
        return nil
    }

    private func adoptTasksFromPreviousLaunch() {
        session.getTasksWithCompletionHandler { [weak self] _, _, downloads in
            Task { @MainActor in
                guard let self else { return }
                for task in downloads where task.state == .running || task.state == .suspended {
                    guard let id = task.taskDescription, self.store.record(for: id) != nil,
                          self.work[id] == nil,
                          self.tasks[id] == nil || self.tasks[id]?.taskIdentifier == task.taskIdentifier else {
                        task.cancel()
                        continue
                    }
                    self.tasks[id] = task
                    if self.generations[id] == nil { self.generations[id] = UUID() }
                    self.store.update(id) { $0.state = .downloading }
                    if task.state == .suspended { task.resume() }
                }
                self.restoring = false
                self.pump()
            }
        }
    }

    private func beginBackgroundWork(_ id: String) {
        #if os(iOS)
        endBackgroundWork(id)
        backgroundWork[id] = UIApplication.shared.beginBackgroundTask(withName: "Finish download") { [weak self] in
            Task { @MainActor in self?.interrupt(id) }
        }
        #endif
    }

    #if os(iOS)
    /// iOS took back the time it had given. The work waits in the queue for the app to be opened
    /// again: started over at once, it would only run out again.
    private func interrupt(_ id: String) {
        guard work[id] != nil else {
            endBackgroundWork(id)
            return
        }
        requeue(id)
    }
    #endif

    private func endBackgroundWork(_ id: String) {
        #if os(iOS)
        if let token = backgroundWork.removeValue(forKey: id), token != .invalid {
            UIApplication.shared.endBackgroundTask(token)
        }
        #endif
    }

    #if os(iOS)
    fileprivate func finishedBackgroundEvents() {
        backgroundCompletionHandler?()
        backgroundCompletionHandler = nil
    }
    #endif
}

private final class DownloadSessionDelegate: NSObject, URLSessionDownloadDelegate {
    /// Set on the main actor and only ever read in tasks that hop there, so that is where it lives.
    @MainActor weak var manager: DownloadManager?
    /// Where a finished file is moved before the manager takes it — on the session's own queue,
    /// before the call returns and the system deletes it. Fixed before the session exists.
    let staging: URL

    init(staging: URL) {
        self.staging = staging
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        Task { @MainActor [weak self] in
            self?.manager?.report(task: downloadTask, received: totalBytesWritten, expected: totalBytesExpectedToWrite)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64) {
        Task { @MainActor [weak self] in
            self?.manager?.report(task: downloadTask, received: fileOffset, expected: expectedTotalBytes)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // URLSession treats an HTTP error page as a successful download. Never install one.
        if let response = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(response.statusCode) {
            Task { @MainActor [weak self] in
                self?.manager?.complete(task: downloadTask, error: DownloadError.http(response.statusCode))
            }
            return
        }
        // Move synchronously: URLSession removes its temporary file as soon as this returns.
        let staged = staging.appendingPathComponent("\(UUID().uuidString).tmp")
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: location, to: staged)
            let size = Int64((try? staged.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            Task { @MainActor [weak self] in
                self?.manager?.finish(task: downloadTask, staged: staged, byteCount: size)
            }
        } catch {
            Task { @MainActor [weak self] in self?.manager?.complete(task: downloadTask, error: error) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        Task { @MainActor [weak self] in self?.manager?.complete(task: task, error: error) }
    }

    #if os(iOS)
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor [weak self] in self?.manager?.finishedBackgroundEvents() }
    }
    #endif
}
