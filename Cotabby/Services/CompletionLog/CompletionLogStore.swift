import AppKit
import Combine
import Foundation
import ImageIO
import Logging
import UniformTypeIdentifiers

/// File overview:
/// The completion log on disk: `recent/` keeps the last `recentLimit` records, `saved/` keeps the
/// ones the user marked (never pruned), and `images/` holds screen captures (HEIC) shared by the
/// records that point at them. A record leaving the recent window moves to `kept/` when it knows what the
/// user typed next, the reference an evaluation needs, and is deleted otherwise. `kept/` holds at
/// most `keptLimit` records, thinned so older months keep fewer than recent days. One JSON file
/// per record, so marking, commenting and replaying rewrite one small file. Everything stays on
/// this Mac.
///
/// The in-memory list is the source for the viewer; file work runs off the main actor in order.
@MainActor
final class CompletionLogStore: ObservableObject {
    // Deinit runs off the main actor: see `OverlayController` on the macOS 15 back-deploy abort.
    nonisolated deinit {}

    static let recentLimit = 100
    static let keptLimit = 1000

    /// Newest first.
    @Published private(set) var records: [CompletionRecord] = []

    let directory: URL
    private var writeChain: Task<Void, Never>?

    init(directory: URL) {
        self.directory = directory
        records = Self.loadRecords(in: directory)
    }

    /// `~/Library/Application Support/<app name>/CompletionLog`.
    static func defaultDirectory(bundle: Bundle = .main) -> URL {
        BundledRuntimeLocator.userRuntimeDirectoryURL(bundle: bundle)
            .deletingLastPathComponent()
            .appendingPathComponent("CompletionLog", isDirectory: true)
    }

    func record(withID id: String) -> CompletionRecord? {
        records.first { $0.id == id }
    }

    /// Adds a record, or counts a repeat of an identical recent request instead of storing it again.
    /// Returns the id of the record that now stands for this request.
    @discardableResult
    func add(_ record: CompletionRecord, screenshot: CGImage?) -> String {
        if let index = records.firstIndex(where: { $0.dedupeKey == record.dedupeKey }) {
            records[index].seenCount += 1
            records[index].lastSeenAt = record.createdAt
            let updated = records[index]
            records.remove(at: index)
            records.insert(updated, at: 0)
            persist(updated)
            return updated.id
        }
        var record = record
        if let screenshot, let image = Self.imageData(screenshot) {
            let name = "\(StableHash.hex(image.data)).\(image.fileExtension)"
            record.screenshotFile = name
            enqueue { [directory] in
                let url = directory.appendingPathComponent("images").appendingPathComponent(name)
                guard !FileManager.default.fileExists(atPath: url.path) else { return }
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? image.data.write(to: url)
            }
        }
        records.insert(record, at: 0)
        persist(record)
        prune()
        return record.id
    }

    func update(_ id: String, _ change: (inout CompletionRecord) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        let oldFolder = records[index].folder
        change(&records[index])
        let record = records[index]
        if oldFolder != record.folder {
            enqueue { [directory] in
                try? FileManager.default.removeItem(at: Self.fileURL(for: record.id, folder: oldFolder, in: directory))
            }
        }
        persist(record)
        if oldFolder == .saved && record.folder != .saved { prune() }
    }

    func delete(_ id: String) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        let record = records.remove(at: index)
        removeFiles(of: record)
    }

    func imageURL(for record: CompletionRecord) -> URL? {
        record.screenshotFile.map { directory.appendingPathComponent("images").appendingPathComponent($0) }
    }

    /// Waits for queued file work; tests read the files afterwards.
    func flush() async {
        await writeChain?.value
    }

    /// Which of the kept records (newest first) to drop when there are too many: the one whose
    /// removal leaves the smallest gap for its age. That keeps the spacing between kept records
    /// proportional to their age, so a week-old stretch keeps about as many as the month before it
    /// and the set reaches back months instead of holding only the last few days. The newest and
    /// the oldest always stay.
    nonisolated static func thinningIndex(_ dates: [Date], now: Date) -> Int? {
        guard dates.count > 2 else { return nil }
        func crowding(_ index: Int) -> Double {
            dates[index - 1].timeIntervalSince(dates[index + 1]) / max(now.timeIntervalSince(dates[index]), 1)
        }
        return (1..<(dates.count - 1)).min { crowding($0) < crowding($1) }
    }

    // MARK: - Private

    private func prune() {
        for record in records.filter({ $0.folder == .recent }).dropFirst(Self.recentLimit) {
            if record.outcome.typedNext != nil {
                keep(record)
            } else {
                records.removeAll { $0.id == record.id }
                removeFiles(of: record)
            }
        }
        var kept = records.filter { $0.folder == .kept }.sorted { $0.createdAt > $1.createdAt }
        while kept.count > Self.keptLimit, let index = Self.thinningIndex(kept.map(\.createdAt), now: Date()) {
            let record = kept.remove(at: index)
            records.removeAll { $0.id == record.id }
            removeFiles(of: record)
        }
    }

    /// Moves a record leaving the recent window to `kept/`; its screen capture stays.
    private func keep(_ record: CompletionRecord) {
        guard let index = records.firstIndex(where: { $0.id == record.id }) else { return }
        records[index].keptAt = Date()
        enqueue { [directory] in
            try? FileManager.default.removeItem(at: Self.fileURL(for: record.id, folder: .recent, in: directory))
        }
        persist(records[index])
    }

    private func removeFiles(of record: CompletionRecord) {
        let stillUsed = record.screenshotFile.map { name in records.contains { $0.screenshotFile == name } } ?? true
        enqueue { [directory] in
            try? FileManager.default.removeItem(at: Self.fileURL(for: record.id, folder: record.folder, in: directory))
            if !stillUsed, let name = record.screenshotFile {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent("images").appendingPathComponent(name))
            }
        }
    }

    private func persist(_ record: CompletionRecord) {
        enqueue { [directory] in
            let url = Self.fileURL(for: record.id, folder: record.folder, in: directory)
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Self.encoder.encode(record).write(to: url, options: .atomic)
            } catch {
                CotabbyLogger.app.error("Completion log record could not be saved: \(error.localizedDescription)")
            }
        }
    }

    private func enqueue(_ work: @escaping @Sendable () -> Void) {
        let previous = writeChain
        writeChain = Task.detached(priority: .utility) {
            await previous?.value
            work()
        }
    }

    nonisolated private static func fileURL(for id: String, folder: CompletionRecord.Folder, in directory: URL) -> URL {
        directory.appendingPathComponent(folder.rawValue).appendingPathComponent("\(id).json")
    }

    nonisolated private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    /// Startup read of every folder (cold path, before the log is shown or written).
    private static func loadRecords(in directory: URL) -> [CompletionRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let urls = [CompletionRecord.Folder.recent, .kept, .saved].flatMap { folder in
            (try? FileManager.default.contentsOfDirectory(
                at: directory.appendingPathComponent(folder.rawValue), includingPropertiesForKeys: nil
            )) ?? []
        }
        return urls.filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(CompletionRecord.self, from: Data(contentsOf: $0)) }
            .sorted { $0.lastSeenAt > $1.lastSeenAt }
    }

    /// The capture at most 3200 pixels wide, as HEIC at quality 0.6, or JPEG where HEIC cannot
    /// encode the image. Re-encoding 12 stored captures, HEIC 0.6 was about half the size of the JPEG 0.7 this
    /// replaced (450 KB against 830 KB) while Vision OCR still read 94% of the same words (JPEG
    /// 0.7: 96%; reading the same picture twice: 98%), so the stored images stay usable for
    /// rerunning OCR. Shrinking the picture lost more words than compressing it harder.
    nonisolated static func imageData(_ image: CGImage) -> (data: Data, fileExtension: String)? {
        for (type, fileExtension) in [(UTType.heic, "heic"), (.jpeg, "jpg")] {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
                continue
            }
            CGImageDestinationAddImage(destination, image, [
                kCGImageDestinationLossyCompressionQuality: 0.6,
                kCGImageDestinationImageMaxPixelSize: 3200
            ] as CFDictionary)
            if CGImageDestinationFinalize(destination) {
                return (data as Data, fileExtension)
            }
        }
        return nil
    }
}

/// FNV-1a, hex encoded: a stable key for de-duplicating requests and images across launches.
nonisolated enum StableHash {
    static func hex(_ data: Data) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return String(format: "%016llx", hash)
    }

    static func hex(_ text: String) -> String {
        hex(Data(text.utf8))
    }
}
