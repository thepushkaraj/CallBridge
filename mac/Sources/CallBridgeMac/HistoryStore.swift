import Combine
import Foundation

/// One received notification, kept so banners that were missed can be
/// reviewed later. Everything here stays on this Mac.
struct HistoryEntry: Identifiable, Codable, Equatable {
    enum Kind: String, Codable {
        case ringing
        case sms
        case test
    }

    let id: UUID
    let date: Date
    let kind: Kind
    let title: String
    let detail: String
    /// Raw message text for sms entries; empty for calls and tests.
    let body: String

    enum CodingKeys: String, CodingKey {
        case id, date, kind, title, detail, body
    }

    init(id: UUID, date: Date, kind: Kind, title: String, detail: String, body: String = "") {
        self.id = id
        self.date = date
        self.kind = kind
        self.title = title
        self.detail = detail
        self.body = body
    }

    // Archives written before the body field existed decode cleanly: the
    // raw message text is recovered from the old "sender — message" detail.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        date = try container.decode(Date.self, forKey: .date)
        kind = try container.decode(Kind.self, forKey: .kind)
        title = try container.decode(String.self, forKey: .title)
        detail = try container.decode(String.self, forKey: .detail)
        if let decodedBody = try container.decodeIfPresent(String.self, forKey: .body) {
            body = decodedBody
        } else if kind == .sms {
            body = Self.legacyBody(fromDetail: detail)
        } else {
            body = ""
        }
    }

    private static func legacyBody(fromDetail detail: String) -> String {
        guard let separator = detail.range(of: " — ") else { return detail }
        return String(detail[separator.upperBound...])
    }
}

extension HistoryEntry.Kind {
    /// Maps a wire event name to a history kind; unknown events are not
    /// recorded.
    init?(event: String) {
        switch event {
        case "ringing": self = .ringing
        case "sms": self = .sms
        case "test": self = .test
        default: return nil
        }
    }
}

/// Local-only record of received notifications: a JSON archive in
/// Application Support, newest first, capped at [maxEntries].
///
/// The switch pauses recording only; stored entries stay browsable and are
/// erased with the Clear button. The archive is readable only by the user.
final class HistoryStore: ObservableObject {
    static let maxEntries = 200

    @Published private(set) var entries: [HistoryEntry] = []

    /// When false no new events are recorded; stored entries are kept.
    @Published var isEnabled: Bool {
        didSet {
            guard oldValue != isEnabled else { return }
            defaults.set(isEnabled, forKey: Self.enabledDefaultsKey)
        }
    }

    private let defaults: UserDefaults
    private let archiveURL: URL
    private let writeQueue = DispatchQueue(label: "callbridge.history", qos: .utility)

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isEnabled = defaults.object(forKey: Self.enabledDefaultsKey) as? Bool ?? false
        archiveURL = Self.archiveURL()
        entries = Self.loadArchive(from: archiveURL)
    }

    /// Appends an entry at the top and persists the archive off the main
    /// thread. No-ops while history is disabled.
    func record(kind: HistoryEntry.Kind, title: String, detail: String, body: String = "") {
        guard isEnabled else { return }
        let entry = HistoryEntry(id: UUID(), date: Date(), kind: kind, title: title, detail: detail, body: body)
        entries.insert(entry, at: 0)
        if entries.count > Self.maxEntries {
            entries.removeLast(entries.count - Self.maxEntries)
        }
        persistSnapshot()
    }

    /// Erases every stored entry, on disk and in memory.
    func clear() {
        entries = []
        let url = archiveURL
        writeQueue.sync {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Waits for all pending archive writes to finish (called before quit).
    func flush() {
        writeQueue.sync {}
    }

    private func persistSnapshot() {
        let snapshot = entries
        let url = archiveURL
        writeQueue.async {
            do {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                try encoder.encode(snapshot).write(to: url, options: .atomic)
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o600],
                    ofItemAtPath: url.path
                )
            } catch {
                appLog("History save failed: \(error.localizedDescription)")
            }
        }
    }

    private struct LossyEntry: Decodable {
        let entry: HistoryEntry?

        init(from decoder: Decoder) throws {
            entry = try? HistoryEntry(from: decoder)
        }
    }

    private static func loadArchive(from url: URL) -> [HistoryEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let entries = try? decoder.decode([HistoryEntry].self, from: data) {
            return entries
        }
        // Keep readable entries instead of discarding the whole archive when
        // a single entry is malformed.
        guard let lossy = try? decoder.decode([LossyEntry].self, from: data) else {
            appLog("History archive could not be read")
            return []
        }
        let entries = lossy.compactMap(\.entry)
        if entries.count < lossy.count {
            appLog("History archive skipped \(lossy.count - entries.count) unreadable entries")
        }
        return entries
    }

    private static func archiveURL() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = support.appendingPathComponent("CallBridge", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directory.path
        )
        return directory.appendingPathComponent("history.json")
    }

    private static let enabledDefaultsKey = "history_enabled"
}
